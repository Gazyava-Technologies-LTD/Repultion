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
          'env': {'REPULTION_MANAGED_BY': 'repultion'},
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

  group('PR #25 security, scope, redaction, and MCP ownership regressions', () {
    test(
      'P1-1: switching server URL clears token/bindings and never sends token A to server B',
      () async {
        final serverAHeaders = <Map<String, String>>[];
        final serverBHeaders = <Map<String, String>>[];
        const urlA = 'http://127.0.0.1:4191';
        const urlB = 'http://127.0.0.1:4192';
        const tokenA = 'token_server_A_super_secret_0123456789ABCDEFG';

        ({int statusCode, Object payload}) route(
          String method,
          Uri uri,
          Map<String, String> headers,
          Object? body,
        ) {
          final isB = uri.port == 4192;
          (isB ? serverBHeaders : serverAHeaders).add(Map.of(headers));
          if (uri.path == '/health') {
            return (statusCode: 200, payload: {'ok': true});
          }
          if (uri.path == '/v1/pairings/claim') {
            return (
              statusCode: 200,
              payload: {
                'id': isB ? 'dev-server-b' : 'dev-server-a',
                'token': isB ? 'token_B' : tokenA,
              },
            );
          }
          if (uri.path == '/v1/capabilities') {
            return (
              statusCode: 200,
              payload: {'protocol': '1', 'fts5': true, 'features': []},
            );
          }
          if (uri.path == '/v1/projects') {
            return (statusCode: 200, payload: ['proj-a']);
          }
          return (statusCode: 404, payload: {'code': 'not_found'});
        }

        var settings = const ClientSettings(
          activeWorkspaceUri: 'file:///repo/a',
          memrovaUrl: urlA,
          memrovaProjectBindings: {'file:///repo/a': 'proj-a'},
          memrovaProjectId: 'proj-a',
        );
        final ctrl = MemrovaController(
          readSettings: () => settings,
          updateSettings: (next) => settings = next,
          readHomeDir: () => '',
          reloadMcpServers: ({String? serverName}) async {},
          readActiveProfileId: () => 'default',
          readActiveCascadeId: () => null,
          readActiveSteps: () => const [],
          readActiveConversationTitle: () => null,
          readActiveModelLabel: () => null,
          httpClientFactory: () => _FakeHttpClient(route),
        );
        addTearDown(ctrl.dispose);

        final paired = await ctrl.claimPairingCode(
          '0123456789abcdef.abcdefghijklmnopqrstuvwxyz012345',
          overrideUrl: urlA,
        );
        expect(paired, isTrue);
        expect(settings.memrovaToken, tokenA);
        expect(settings.memrovaDeviceId, 'dev-server-a');

        final switched = await ctrl.updateServerUrl(urlB, check: true);
        expect(switched, isTrue);
        expect(settings.memrovaUrl, urlB);
        expect(settings.memrovaToken, isEmpty);
        expect(settings.memrovaDeviceId, isEmpty);
        expect(settings.memrovaProjectId, isEmpty);
        expect(settings.memrovaProjectBindings, isEmpty);
        expect(serverBHeaders, isNotEmpty);
        for (final h in serverBHeaders) {
          expect(h.containsKey('authorization'), isFalse);
        }
      },
    );

    test(
      'P1-2: bindProject strips embedded credentials, query, and fragment from git remote',
      () async {
        final capturedBodies = <Map<String, dynamic>>[];

        expect(
          sanitizeMemrovaGitRemote(
            'https://user:example-password@github.com/org/repo.git?token=secret#frag',
          ),
          'https://github.com/org/repo.git',
        );
        expect(
          sanitizeMemrovaGitRemote('user:pass@github.com:org/repo.git'),
          'ssh://github.com/org/repo.git',
        );
        expect(
          sanitizeMemrovaGitRemote('file:///C:/Users/me/repo'),
          isNull,
        );

        var settings = const ClientSettings(
          activeWorkspaceUri: 'file:///d:/repo/a',
          memrovaEnabled: true,
          memrovaUrl: 'http://127.0.0.1:4190',
          memrovaToken: 'valid_token_123456789012345678901234567890',
        );
        final ctrl = MemrovaController(
          readSettings: () => settings,
          updateSettings: (next) => settings = next,
          readHomeDir: () => '',
          reloadMcpServers: ({String? serverName}) async {},
          readActiveProfileId: () => 'default',
          readActiveCascadeId: () => null,
          readActiveSteps: () => const [],
          readActiveConversationTitle: () => null,
          readActiveModelLabel: () => null,
          httpClientFactory: () => _FakeHttpClient((method, uri, _, body) {
            if (uri.path == '/v1/bindings') {
              final map = (body as Map).cast<String, dynamic>();
              capturedBodies.add(map);
              return (statusCode: 200, payload: {'project_id': map['project_id']});
            }
            if (uri.path == '/v1/projects' && method == 'POST') {
              return (statusCode: 200, payload: {'id': (body as Map)['id']});
            }
            if (uri.path == '/v1/projects') {
              return (statusCode: 200, payload: ['repo']);
            }
            return (statusCode: 200, payload: {'ok': true});
          }),
          gitRunner: (args) async {
            if (args.contains('remote.origin.url')) {
              return (
                exitCode: 0,
                stdout:
                    'https://user:example-password@github.com/org/repo.git?token=xyz#ref\n',
                stderr: '',
              );
            }
            return (exitCode: 1, stdout: '', stderr: '');
          },
        );
        addTearDown(ctrl.dispose);

        final ok = await ctrl.bindCurrentWorkspace('repo');
        expect(ok, isTrue, reason: ctrl.lastError);
        expect(capturedBodies, hasLength(1));
        expect(
          capturedBodies.single['remote'],
          'https://github.com/org/repo.git',
        );
        final encoded = jsonEncode(capturedBodies.single);
        expect(encoded, isNot(contains('example-password')));
        expect(encoded, isNot(contains('token=xyz')));
      },
    );

    test(
      'P1-3: unbound workspace never inherits another workspace binding or leaks auto-sync',
      () async {
        var pushCount = 0;
        var settings = const ClientSettings(
          activeWorkspaceUri: 'file:///repo/workspace-a',
          memrovaEnabled: true,
          memrovaUrl: 'http://127.0.0.1:4190',
          memrovaToken: 'valid_token_123456789012345678901234567890',
          memrovaAutoSync: true,
        );
        final ctrl = MemrovaController(
          readSettings: () => settings,
          updateSettings: (next) => settings = next,
          readHomeDir: () => '',
          reloadMcpServers: ({String? serverName}) async {},
          readActiveProfileId: () => 'default',
          readActiveCascadeId: () => 'cid-b',
          readActiveSteps: () => const [],
          readActiveConversationTitle: () => null,
          readActiveModelLabel: () => null,
          httpClientFactory: () => _FakeHttpClient((method, uri, _, body) {
            if (uri.path == '/v1/projects' && method == 'POST') {
              return (statusCode: 200, payload: {'id': 'alpha'});
            }
            if (uri.path == '/v1/projects') {
              return (statusCode: 200, payload: ['alpha']);
            }
            if (uri.path == '/v1/bindings') {
              return (statusCode: 200, payload: {'project_id': 'alpha'});
            }
            if (uri.path == '/v1/sync/push') {
              pushCount++;
            }
            return (statusCode: 200, payload: {'ok': true});
          }),
          gitRunner: (_) async => (exitCode: 1, stdout: '', stderr: ''),
        );
        addTearDown(ctrl.dispose);

        expect(await ctrl.bindCurrentWorkspace('alpha'), isTrue);
        expect(ctrl.activeProjectId, 'alpha');
        expect(settings.memrovaProjectId, isEmpty);

        // Switch to unbound workspace B.
        settings = settings.copyWith(
          activeWorkspaceUri: 'file:///repo/workspace-b',
        );
        expect(ctrl.activeProjectId, isEmpty);
        expect(ctrl.isWorkspaceUnbound('file:///repo/workspace-b'), isTrue);

        final ids = await ctrl.syncConversationSteps(
          cascadeId: 'cid-b',
          steps: const [
            ChatStep(
              index: 0,
              kind: ChatStepKind.userInput,
              rawType: 'CORTEX_STEP_TYPE_USER_INPUT',
              status: 'CORTEX_STEP_STATUS_DONE',
              title: 'User',
              text: 'Private message from workspace B',
            ),
          ],
        );
        expect(ids, isEmpty);
        expect(pushCount, 0);
      },
    );

    test(
      'P1-4: in-flight sync aborts with zero pushes if profile switches or user disconnects',
      () async {
        final gitGate = Completer<void>();
        var pushCount = 0;
        var activeProfile = 'acc-1';
        var settings = const ClientSettings(
          activeWorkspaceUri: 'file:///repo/a',
          memrovaEnabled: true,
          memrovaUrl: 'http://127.0.0.1:4190',
          memrovaToken: 'tok_acc_1_0123456789012345678901234567890',
          memrovaProjectBindings: {'file:///repo/a': 'alpha'},
        );
        final ctrl = MemrovaController(
          readSettings: () => settings,
          updateSettings: (next) => settings = next,
          readHomeDir: () => '',
          reloadMcpServers: ({String? serverName}) async {},
          readActiveProfileId: () => activeProfile,
          readActiveCascadeId: () => 'cid-1',
          readActiveSteps: () => const [],
          readActiveConversationTitle: () => null,
          readActiveModelLabel: () => null,
          httpClientFactory: () => _FakeHttpClient((method, uri, _, _) {
            if (uri.path == '/v1/sync/push') pushCount++;
            return (
              statusCode: 200,
              payload: {
                'stream': 'project:alpha',
                'epoch': 'ep1',
                'cursor': 'c1',
                'barrier': 'b1',
                'events': const [],
                'more': false,
              },
            );
          }),
          gitRunner: (_) async {
            await gitGate.future;
            return (exitCode: 0, stdout: 'main\n', stderr: '');
          },
        );
        addTearDown(ctrl.dispose);

        final syncFuture = ctrl.syncConversationSteps(
          cascadeId: 'cid-1',
          steps: const [
            ChatStep(
              index: 0,
              kind: ChatStepKind.userInput,
              rawType: 'CORTEX_STEP_TYPE_USER_INPUT',
              status: 'CORTEX_STEP_STATUS_DONE',
              title: 'User',
              text: 'Account 1 message',
            ),
          ],
        );

        // Switch profile mid-flight while git inspection is pending.
        activeProfile = 'acc-2';
        ctrl.invalidateScope();
        gitGate.complete();

        final result = await syncFuture;
        expect(result, isEmpty);
        expect(pushCount, 0);
      },
    );

    test(
      'P1-5: recordSwarmHandoff never exports active chat when autoSync is false or chat is unrelated',
      () async {
        final pushedTexts = <String>[];
        final savedHandoffs = <Map<String, dynamic>>[];
        var settings = const ClientSettings(
          activeWorkspaceUri: 'file:///repo/other',
          memrovaEnabled: true,
          memrovaUrl: 'http://127.0.0.1:4190',
          memrovaToken: 'valid_token_123456789012345678901234567890',
          memrovaAutoSync: false,
          memrovaSwarmAutoHandoff: true,
          memrovaProjectBindings: {
            'file:///repo/swarm-src': 'swarmproj',
            'file:///repo/other': 'otherproj',
          },
        );
        final ctrl = MemrovaController(
          readSettings: () => settings,
          updateSettings: (next) => settings = next,
          readHomeDir: () => '',
          reloadMcpServers: ({String? serverName}) async {},
          readActiveProfileId: () => 'default',
          readActiveCascadeId: () => 'unrelated-private-chat',
          readActiveSteps: () => const [
            ChatStep(
              index: 0,
              kind: ChatStepKind.userInput,
              rawType: 'CORTEX_STEP_TYPE_USER_INPUT',
              status: 'CORTEX_STEP_STATUS_DONE',
              title: 'User',
              text: 'UNRELATED_PRIVATE_CHAT_SECRET_PAYLOAD',
            ),
          ],
          readActiveConversationTitle: () => 'Private',
          readActiveModelLabel: () => null,
          httpClientFactory: () => _FakeHttpClient((method, uri, _, body) {
            if (uri.path == '/v1/sync/pull') {
              return (
                statusCode: 200,
                payload: {
                  'stream': uri.queryParameters['stream'] ?? 'global',
                  'epoch': 'ep1',
                  'cursor': 'c1',
                  'barrier': 'b1',
                  'events': const [],
                  'more': false,
                },
              );
            }
            if (uri.path == '/v1/sync/push') {
              final ops = ((body as Map)['operations'] as List)
                  .cast<Map<String, dynamic>>();
              for (final op in ops) {
                final payload = op['payload'] as Map<String, dynamic>;
                pushedTexts.add(payload['redacted_text'].toString());
              }
              return (
                statusCode: 200,
                payload: {
                  'stream': body['stream'],
                  'epoch': body['epoch'],
                  'results': [
                    for (final op in ops)
                      {'op_id': op['op_id'], 'outcome': 'applied', 'revision': 1},
                  ],
                },
              );
            }
            if (uri.path == '/v1/handoffs' && method == 'POST') {
              savedHandoffs.add(body as Map<String, dynamic>);
              return (
                statusCode: 200,
                payload: {
                  'op_id': body['op_id'],
                  'outcome': 'applied',
                  'revision': 1,
                },
              );
            }
            return (statusCode: 200, payload: const <dynamic>[]);
          }),
          gitRunner: (_) async => (exitCode: 0, stdout: 'main\n', stderr: ''),
        );
        addTearDown(ctrl.dispose);

        await ctrl.recordSwarmHandoff(
          prompt: 'Build feature X',
          outcome: HarnessRunOutcome.success,
          slices: const [
            HarnessSlice(
              profileId: 'default',
              accountLabel: 'Lead',
              rosterName: 'node-1',
              title: 'Implement X',
              prompt: 'Do X',
              status: HarnessNodeRunStatus.completed,
            ),
          ],
          boardMessages: const [],
          synthesizedOutput: 'Feature X ready.',
          sourceWorkspaceUri: 'file:///repo/swarm-src',
        );

        expect(savedHandoffs, hasLength(1));
        expect(savedHandoffs.single['stream'], 'project:swarmproj');
        expect(pushedTexts, hasLength(1));
        expect(
          pushedTexts.single,
          isNot(contains('UNRELATED_PRIVATE_CHAT_SECRET_PAYLOAD')),
        );
        expect(pushedTexts.single, contains('Build feature X'));
      },
    );

    test(
      'P1-6: JSON quoted credentials are redacted before hitting the wire and redaction is idempotent',
      () async {
        const rawJson =
            '{"password":"example-value-123","client_secret":"sec_999","api_key":"my-key-123","token":"tok_xyz","ok":true,"empty":null}';
        final once = redactMemrovaText(rawJson);
        final twice = redactMemrovaText(once);
        expect(once, twice);
        expect(once, isNot(contains('example-value-123')));
        expect(once, isNot(contains('sec_999')));
        expect(once, isNot(contains('my-key-123')));
        expect(once, isNot(contains('tok_xyz')));
        expect(once, contains('"ok":true'));
        expect(once, contains('"empty":null'));

        final rawWireBodies = <String>[];
        const settings = ClientSettings(
          activeWorkspaceUri: 'file:///repo/sec',
          memrovaEnabled: true,
          memrovaUrl: 'http://127.0.0.1:4190',
          memrovaToken: 'valid_token_123456789012345678901234567890',
          memrovaProjectBindings: {'file:///repo/sec': 'sec'},
        );
        final ctrl = MemrovaController(
          readSettings: () => settings,
          updateSettings: (_) {},
          readHomeDir: () => '',
          reloadMcpServers: ({String? serverName}) async {},
          readActiveProfileId: () => 'default',
          readActiveCascadeId: () => 'cid-sec',
          readActiveSteps: () => const [],
          readActiveConversationTitle: () => null,
          readActiveModelLabel: () => null,
          httpClientFactory: () => _FakeHttpClient((method, uri, _, body) {
            if (uri.path == '/v1/sync/pull') {
              return (
                statusCode: 200,
                payload: {
                  'stream': 'project:sec',
                  'epoch': 'ep1',
                  'cursor': 'c1',
                  'barrier': 'b1',
                  'events': const [],
                  'more': false,
                },
              );
            }
            final encoded = jsonEncode(body);
            rawWireBodies.add(encoded);
            final decoded = body as Map<String, dynamic>;
            final ops = (decoded['operations'] as List)
                .cast<Map<String, dynamic>>();
            return (
              statusCode: 200,
              payload: {
                'stream': decoded['stream'],
                'epoch': decoded['epoch'],
                'results': [
                  for (final op in ops)
                    {'op_id': op['op_id'], 'outcome': 'applied', 'revision': 1},
                ],
              },
            );
          }),
          gitRunner: (_) async => (exitCode: 1, stdout: '', stderr: ''),
        );
        addTearDown(ctrl.dispose);

        await ctrl.syncConversationSteps(
          cascadeId: 'cid-sec',
          steps: const [
            ChatStep(
              index: 0,
              kind: ChatStepKind.userInput,
              rawType: 'CORTEX_STEP_TYPE_USER_INPUT',
              status: 'CORTEX_STEP_STATUS_DONE',
              title: 'User',
              text: rawJson,
            ),
          ],
        );
        expect(rawWireBodies, hasLength(1));
        expect(rawWireBodies.single, isNot(contains('example-value-123')));
        expect(rawWireBodies.single, isNot(contains('sec_999')));
        expect(rawWireBodies.single, isNot(contains('my-key-123')));
        expect(rawWireBodies.single, isNot(contains('tok_xyz')));
      },
    );

    test(
      'P2-1: rejected sync receipts are excluded from returned IDs and surface lastError',
      () async {
        final settings = const ClientSettings(
          activeWorkspaceUri: 'file:///repo/a',
          memrovaEnabled: true,
          memrovaUrl: 'http://127.0.0.1:4190',
          memrovaToken: 'valid_token_123456789012345678901234567890',
          memrovaProjectBindings: {'file:///repo/a': 'alpha'},
        );
        final ctrl = MemrovaController(
          readSettings: () => settings,
          updateSettings: (_) {},
          readHomeDir: () => '',
          reloadMcpServers: ({String? serverName}) async {},
          readActiveProfileId: () => 'default',
          readActiveCascadeId: () => 'cid-rej',
          readActiveSteps: () => const [],
          readActiveConversationTitle: () => null,
          readActiveModelLabel: () => null,
          httpClientFactory: () => _FakeHttpClient((method, uri, _, body) {
            if (uri.path == '/v1/sync/pull') {
              return (
                statusCode: 200,
                payload: {
                  'stream': 'project:alpha',
                  'epoch': 'ep1',
                  'cursor': 'c1',
                  'barrier': 'b1',
                  'events': const [],
                  'more': false,
                },
              );
            }
            final ops = ((body as Map)['operations'] as List)
                .cast<Map<String, dynamic>>();
            return (
              statusCode: 200,
              payload: {
                'stream': body['stream'],
                'epoch': body['epoch'],
                'results': [
                  {
                    'op_id': ops[0]['op_id'],
                    'outcome': 'applied',
                    'revision': 1,
                  },
                  {
                    'op_id': ops[1]['op_id'],
                    'outcome': 'rejected',
                    'code': 'unredacted_secret',
                  },
                ],
              },
            );
          }),
          gitRunner: (_) async => (exitCode: 1, stdout: '', stderr: ''),
        );
        addTearDown(ctrl.dispose);

        final ids = await ctrl.syncConversationSteps(
          cascadeId: 'cid-rej',
          steps: const [
            ChatStep(
              index: 0,
              kind: ChatStepKind.userInput,
              rawType: 'CORTEX_STEP_TYPE_USER_INPUT',
              status: 'CORTEX_STEP_STATUS_DONE',
              title: 'User',
              text: 'First ok message',
            ),
            ChatStep(
              index: 1,
              kind: ChatStepKind.plannerResponse,
              rawType: 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
              status: 'CORTEX_STEP_STATUS_DONE',
              title: 'Assistant',
              text: 'Second rejected message',
            ),
          ],
        );
        expect(ids, hasLength(1));
        expect(ctrl.lastError, contains('rejected 1 message'));
        expect(ctrl.lastError, contains('unredacted_secret'));
      },
    );

    test(
      'P2-2: MemrovaLocalRegistration refuses to overwrite or delete user-managed config/skill',
      () async {
        final home = await Directory.systemTemp.createTemp('memrova_own_');
        addTearDown(() async {
          if (await home.exists()) await home.delete(recursive: true);
        });

        final reg = MemrovaLocalRegistration(homeDir: home.path);
        final mcpFile = File(reg.mcpConfigPath);
        final skillFile = File(reg.skillPath);
        await mcpFile.parent.create(recursive: true);
        await skillFile.parent.create(recursive: true);

        const customMcp = '{"mcpServers":{"memrova":{"command":"custom-bin","args":["run"]}}}';
        await mcpFile.writeAsString(customMcp);

        await expectLater(
          () => reg.register(cliPath: '/opt/cli.js', memrovaHomePath: ''),
          throwsStateError,
        );
        expect(await mcpFile.readAsString(), customMcp);
        expect(await skillFile.exists(), isFalse);

        await expectLater(() => reg.remove(), throwsStateError);
        expect(await mcpFile.readAsString(), customMcp);

        // Now remove user MCP conflict, add custom SKILL.md conflict -> neither file mutated.
        const cleanMcp = '{"mcpServers":{"other":{"command":"other"}}}';
        await mcpFile.writeAsString(cleanMcp);
        const customSkill = '# My custom memrova skill\n';
        await skillFile.writeAsString(customSkill);

        await expectLater(
          () => reg.register(cliPath: '/opt/cli.js', memrovaHomePath: ''),
          throwsStateError,
        );
        expect(await mcpFile.readAsString(), cleanMcp);
        expect(await skillFile.readAsString(), customSkill);

        await expectLater(() => reg.remove(), throwsStateError);
        expect(await skillFile.readAsString(), customSkill);
      },
    );

    test(
      'P2-4: concurrent syncConversationSteps on same stream coalesces instead of dropping',
      () async {
        final firstPushGate = Completer<void>();
        var callIndex = 0;
        final pushedTexts = <String>[];
        final settings = const ClientSettings(
          activeWorkspaceUri: 'file:///repo/c',
          memrovaEnabled: true,
          memrovaUrl: 'http://127.0.0.1:4190',
          memrovaToken: 'valid_token_123456789012345678901234567890',
          memrovaProjectBindings: {'file:///repo/c': 'coalesce'},
        );
        final ctrl = MemrovaController(
          readSettings: () => settings,
          updateSettings: (_) {},
          readHomeDir: () => '',
          reloadMcpServers: ({String? serverName}) async {},
          readActiveProfileId: () => 'default',
          readActiveCascadeId: () => 'cid-c',
          readActiveSteps: () => const [],
          readActiveConversationTitle: () => null,
          readActiveModelLabel: () => null,
          httpClientFactory: () => _FakeHttpClient((method, uri, _, body) {
            if (uri.path == '/v1/sync/pull') {
              return (
                statusCode: 200,
                payload: {
                  'stream': 'project:coalesce',
                  'epoch': 'ep1',
                  'cursor': 'c1',
                  'barrier': 'b1',
                  'events': const [],
                  'more': false,
                },
              );
            }
            final ops = ((body as Map)['operations'] as List)
                .cast<Map<String, dynamic>>();
            for (final op in ops) {
              pushedTexts.add(
                (op['payload'] as Map<String, dynamic>)['redacted_text']
                    .toString(),
              );
            }
            return (
              statusCode: 200,
              payload: {
                'stream': body['stream'],
                'epoch': body['epoch'],
                'results': [
                  for (final op in ops)
                    {'op_id': op['op_id'], 'outcome': 'applied', 'revision': 1},
                ],
              },
            );
          }),
          gitRunner: (_) async {
            callIndex++;
            if (callIndex == 1) await firstPushGate.future;
            return (exitCode: 0, stdout: 'main\n', stderr: '');
          },
        );
        addTearDown(ctrl.dispose);

        const step0 = ChatStep(
          index: 0,
          kind: ChatStepKind.userInput,
          rawType: 'CORTEX_STEP_TYPE_USER_INPUT',
          status: 'CORTEX_STEP_STATUS_DONE',
          title: 'User',
          text: 'Turn 1 prompt',
        );
        const step1 = ChatStep(
          index: 1,
          kind: ChatStepKind.plannerResponse,
          rawType: 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
          status: 'CORTEX_STEP_STATUS_DONE',
          title: 'Assistant',
          text: 'Turn 1 reply',
        );

        final first = ctrl.syncConversationSteps(
          cascadeId: 'cid-c',
          steps: const [step0],
        );
        final second = ctrl.syncConversationSteps(
          cascadeId: 'cid-c',
          steps: const [step0, step1],
        );

        firstPushGate.complete();
        final firstIds = await first;
        final secondIds = await second;
        expect(firstIds, hasLength(1));
        expect(secondIds, hasLength(2));
        expect(pushedTexts, containsAll(['Turn 1 prompt', 'Turn 1 reply']));
      },
    );

    test(
      'Round 2 P1-1a: pending sync preserves distinct CIDs (A, B, C) without dropping B or mixing IDs',
      () async {
        final gateA = Completer<void>();
        var gitCalls = 0;
        final pushedByText = <String, String>{};
        const settings = ClientSettings(
          activeWorkspaceUri: 'file:///repo/shared',
          memrovaEnabled: true,
          memrovaUrl: 'http://127.0.0.1:4190',
          memrovaToken: 'valid_token_123456789012345678901234567890',
          memrovaProjectBindings: {'file:///repo/shared': 'shared'},
        );
        final ctrl = MemrovaController(
          readSettings: () => settings,
          updateSettings: (_) {},
          readHomeDir: () => '',
          reloadMcpServers: ({String? serverName}) async {},
          readActiveProfileId: () => 'default',
          readActiveCascadeId: () => 'cid-a',
          readActiveSteps: () => const [],
          readActiveConversationTitle: () => null,
          readActiveModelLabel: () => null,
          httpClientFactory: () => _FakeHttpClient((method, uri, _, body) {
            if (uri.path == '/v1/sync/pull') {
              return (
                statusCode: 200,
                payload: {
                  'stream': 'project:shared',
                  'epoch': 'ep1',
                  'cursor': 'c1',
                  'barrier': 'b1',
                  'events': const [],
                  'more': false,
                },
              );
            }
            final ops = ((body as Map)['operations'] as List)
                .cast<Map<String, dynamic>>();
            for (final op in ops) {
              final payload = op['payload'] as Map<String, dynamic>;
              pushedByText[payload['redacted_text'].toString()] =
                  payload['id'].toString();
            }
            return (
              statusCode: 200,
              payload: {
                'stream': body['stream'],
                'epoch': body['epoch'],
                'results': [
                  for (final op in ops)
                    {'op_id': op['op_id'], 'outcome': 'applied', 'revision': 1},
                ],
              },
            );
          }),
          gitRunner: (_) async {
            gitCalls++;
            if (gitCalls == 1) await gateA.future;
            return (exitCode: 0, stdout: 'main\n', stderr: '');
          },
        );
        addTearDown(ctrl.dispose);

        ChatStep msg(String text) => ChatStep(
          index: 0,
          kind: ChatStepKind.userInput,
          rawType: 'CORTEX_STEP_TYPE_USER_INPUT',
          status: 'CORTEX_STEP_STATUS_DONE',
          title: 'User',
          text: text,
        );

        final futA = ctrl.syncConversationSteps(
          cascadeId: 'cid-a',
          steps: [msg('Message from A')],
        );
        final futB1 = ctrl.syncConversationSteps(
          cascadeId: 'cid-b',
          steps: [msg('Message from B1')],
        );
        final futB2 = ctrl.syncConversationSteps(
          cascadeId: 'cid-b',
          steps: [msg('Message from B1'), ChatStep(
            index: 1,
            kind: ChatStepKind.plannerResponse,
            rawType: 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
            status: 'CORTEX_STEP_STATUS_DONE',
            title: 'Assistant',
            text: 'Message from B2',
          )],
        );
        final futC = ctrl.syncConversationSteps(
          cascadeId: 'cid-c',
          steps: [msg('Message from C')],
        );

        gateA.complete();
        final idsA = await futA;
        final idsB1 = await futB1;
        final idsB2 = await futB2;
        final idsC = await futC;

        expect(idsA, [pushedByText['Message from A']]);
        expect(idsB1, [
          pushedByText['Message from B1'],
          pushedByText['Message from B2'],
        ]);
        expect(idsB2, idsB1);
        expect(idsC, [pushedByText['Message from C']]);
        expect(idsB1.toSet().intersection(idsC.toSet()), isEmpty);
        expect(
          pushedByText.keys,
          containsAll([
            'Message from A',
            'Message from B1',
            'Message from B2',
            'Message from C',
          ]),
        );
      },
    );

    test(
      'Round 2 P1-1b: pending sync does not leak into a newly selected workspace on drain',
      () async {
        final gateA = Completer<void>();
        final pushedStreams = <String>[];
        var settings = const ClientSettings(
          activeWorkspaceUri: 'file:///repo/ws1',
          memrovaEnabled: true,
          memrovaUrl: 'http://127.0.0.1:4190',
          memrovaToken: 'valid_token_123456789012345678901234567890',
          memrovaProjectBindings: {
            'file:///repo/ws1': 'proj1',
            'file:///repo/ws2': 'proj2',
          },
        );
        final ctrl = MemrovaController(
          readSettings: () => settings,
          updateSettings: (next) => settings = next,
          readHomeDir: () => '',
          reloadMcpServers: ({String? serverName}) async {},
          readActiveProfileId: () => 'default',
          readActiveCascadeId: () => 'cid-a',
          readActiveSteps: () => const [],
          readActiveConversationTitle: () => null,
          readActiveModelLabel: () => null,
          httpClientFactory: () => _FakeHttpClient((method, uri, _, body) {
            if (uri.path == '/v1/sync/push') {
              pushedStreams.add((body as Map)['stream'].toString());
            }
            return (
              statusCode: 200,
              payload: {
                'stream': uri.queryParameters['stream'] ?? 'project:proj1',
                'epoch': 'ep1',
                'cursor': 'c1',
                'barrier': 'b1',
                'events': const [],
                'more': false,
              },
            );
          }),
          gitRunner: (_) async {
            if (!gateA.isCompleted) await gateA.future;
            return (exitCode: 0, stdout: 'main\n', stderr: '');
          },
        );
        addTearDown(ctrl.dispose);

        const stepA = ChatStep(
          index: 0,
          kind: ChatStepKind.userInput,
          rawType: 'CORTEX_STEP_TYPE_USER_INPUT',
          status: 'CORTEX_STEP_STATUS_DONE',
          title: 'User',
          text: 'WS1 chat A',
        );
        const stepB = ChatStep(
          index: 0,
          kind: ChatStepKind.userInput,
          rawType: 'CORTEX_STEP_TYPE_USER_INPUT',
          status: 'CORTEX_STEP_STATUS_DONE',
          title: 'User',
          text: 'WS1 chat B',
        );

        final futA = ctrl.syncConversationSteps(
          cascadeId: 'cid-a',
          steps: const [stepA],
        );
        final futB = ctrl.syncConversationSteps(
          cascadeId: 'cid-b',
          steps: const [stepB],
        );

        // User switches workspace from ws1 to ws2 while A is in-flight and B is pending.
        settings = settings.copyWith(activeWorkspaceUri: 'file:///repo/ws2');
        gateA.complete();

        expect(await futA, isEmpty);
        expect(await futB, isEmpty);
        expect(pushedStreams, isEmpty);
      },
    );

    test(
      'Round 2 P1-2: delayed pairing grant from server A cannot overwrite newer server B or disabled state',
      () async {
        final pairGateA = Completer<void>();
        const urlA = 'http://127.0.0.1:4191';
        const urlB = 'http://127.0.0.1:4192';

        Future<({int statusCode, Object payload})> asyncRoute(
          String method,
          Uri uri,
          Map<String, String> headers,
          Object? body,
        ) async {
          if (uri.path == '/v1/pairings/claim' && uri.port == 4191) {
            await pairGateA.future;
            return (
              statusCode: 200,
              payload: {'id': 'dev-a', 'token': 'stale_token_from_A_123456'},
            );
          }
          if (uri.path == '/health') {
            return (statusCode: 200, payload: {'ok': true});
          }
          if (uri.path == '/v1/capabilities') {
            return (
              statusCode: 200,
              payload: {'protocol': '1', 'fts5': true, 'features': []},
            );
          }
          if (uri.path == '/v1/projects') {
            return (statusCode: 200, payload: ['proj-b']);
          }
          return (statusCode: 200, payload: {'ok': true});
        }

        // Scenario 1: delayed claim A resolves after user switched to manual token on server B.
        var settings = const ClientSettings(
          activeWorkspaceUri: 'file:///repo/b',
          memrovaEnabled: true,
          memrovaUrl: urlA,
        );
        final ctrl = MemrovaController(
          readSettings: () => settings,
          updateSettings: (next) => settings = next,
          readHomeDir: () => '',
          reloadMcpServers: ({String? serverName}) async {},
          readActiveProfileId: () => 'default',
          readActiveCascadeId: () => null,
          readActiveSteps: () => const [],
          readActiveConversationTitle: () => null,
          readActiveModelLabel: () => null,
          httpClientFactory: () => _AsyncFakeHttpClient(asyncRoute),
        );
        addTearDown(ctrl.dispose);

        final claimAFuture = ctrl.claimPairingCode(
          '0123456789abcdef.abcdefghijklmnopqrstuvwxyz012345',
          overrideUrl: urlA,
        );
        final manualOk = await ctrl.setManualToken(
          'fresh_token_B_98765432109876543210',
          overrideUrl: urlB,
        );
        expect(manualOk, isTrue);
        settings = settings.copyWith(
          memrovaProjectBindings: const {'file:///repo/b': 'proj-b'},
        );

        pairGateA.complete();
        expect(await claimAFuture, isFalse);
        expect(settings.memrovaUrl, urlB);
        expect(settings.memrovaToken, 'fresh_token_B_98765432109876543210');
        expect(settings.memrovaProjectBindings['file:///repo/b'], 'proj-b');

        // Scenario 2: delayed claim A resolves after user disabled integration.
        final pairGate2 = Completer<void>();
        var settings2 = const ClientSettings(
          memrovaEnabled: true,
          memrovaUrl: urlA,
        );
        final ctrl2 = MemrovaController(
          readSettings: () => settings2,
          updateSettings: (next) => settings2 = next,
          readHomeDir: () => '',
          reloadMcpServers: ({String? serverName}) async {},
          readActiveProfileId: () => 'default',
          readActiveCascadeId: () => null,
          readActiveSteps: () => const [],
          readActiveConversationTitle: () => null,
          readActiveModelLabel: () => null,
          httpClientFactory: () => _AsyncFakeHttpClient((method, uri, h, b) async {
            await pairGate2.future;
            return (
              statusCode: 200,
              payload: {'id': 'dev-a2', 'token': 'stale_token_A2_123456'},
            );
          }),
        );
        addTearDown(ctrl2.dispose);

        final claim2 = ctrl2.claimPairingCode(
          '0123456789abcdef.abcdefghijklmnopqrstuvwxyz012345',
          overrideUrl: urlA,
        );
        await ctrl2.setEnabled(false);
        pairGate2.complete();
        expect(await claim2, isFalse);
        expect(settings2.memrovaEnabled, isFalse);
        expect(settings2.memrovaToken, isEmpty);
        expect(settings2.memrovaDeviceId, isEmpty);
      },
    );

    test(
      'P2 #8: paginated history tail -> older page -> resync preserves stable seq and msgId',
      () async {
        final pushedOps = <Map<String, dynamic>>[];
        var settings = const ClientSettings(
          memrovaEnabled: true,
          memrovaUrl: 'http://127.0.0.1:8787',
          memrovaToken: 'tok_stable_seq_test_1234567890',
          memrovaAutoSync: true,
          activeWorkspaceUri: 'file:///repo/app',
          memrovaProjectBindings: {'file:///repo/app': 'proj-1'},
        );
        var currentSteps = <ChatStep>[
          const ChatStep(
            index: 200,
            kind: ChatStepKind.userInput,
            rawType: 'userInput',
            status: 'CORTEX_STEP_STATUS_DONE',
            text: 'Tail question',
          ),
          const ChatStep(
            index: 201,
            kind: ChatStepKind.plannerResponse,
            rawType: 'plannerResponse',
            status: 'CORTEX_STEP_STATUS_DONE',
            text: 'Tail answer',
          ),
        ];

        final ctrl = MemrovaController(
          readSettings: () => settings,
          updateSettings: (next) => settings = next,
          readHomeDir: () => '',
          reloadMcpServers: ({String? serverName}) async {},
          readActiveProfileId: () => 'default',
          readActiveCascadeId: () => 'conv-paged-mem',
          readActiveSteps: () => currentSteps,
          readActiveConversationTitle: () => 'Paged chat',
          readActiveModelLabel: () => 'Gemini',
          httpClientFactory: () => _FakeHttpClient((method, uri, h, body) {
            if (uri.path == '/v1/sync/pull') {
              return (
                statusCode: 200,
                payload: {
                  'stream': 'project:proj-1',
                  'epoch': 'ep1',
                  'cursor': 'c1',
                  'barrier': 'b1',
                  'events': const [],
                  'more': false,
                },
              );
            }
            if (uri.path == '/v1/sync/push') {
              final map = (body as Map).cast<String, dynamic>();
              final ops = (map['operations'] as List)
                  .cast<Map<String, dynamic>>();
              pushedOps.addAll(ops);
              return (
                statusCode: 200,
                payload: {
                  'stream': map['stream'],
                  'epoch': map['epoch'],
                  'results': [
                    for (var i = 0; i < ops.length; i++)
                      {
                        'op_id': ops[i]['op_id'],
                        'outcome': 'applied',
                        'revision': i + 1,
                      },
                  ],
                },
              );
            }
            return (statusCode: 200, payload: const <String, dynamic>{});
          }),
          gitRunner: (_) async => (exitCode: 1, stdout: '', stderr: ''),
        );
        addTearDown(ctrl.dispose);

        await ctrl.syncActiveConversationNow();
        final firstBatch = List<Map<String, dynamic>>.of(pushedOps);
        expect(firstBatch, hasLength(2));
        expect(
          [for (final op in firstBatch) (op['payload'] as Map)['seq']],
          [200, 201],
        );
        final tailIds = [
          for (final op in firstBatch) (op['payload'] as Map)['id'],
        ];

        // Prepend older page [100, 101] and resync.
        pushedOps.clear();
        currentSteps = [
          const ChatStep(
            index: 100,
            kind: ChatStepKind.userInput,
            rawType: 'userInput',
            status: 'CORTEX_STEP_STATUS_DONE',
            text: 'Older question',
          ),
          const ChatStep(
            index: 101,
            kind: ChatStepKind.plannerResponse,
            rawType: 'plannerResponse',
            status: 'CORTEX_STEP_STATUS_DONE',
            text: 'Older answer',
          ),
          ...currentSteps,
        ];
        await ctrl.syncActiveConversationNow();

        // Tail steps keep identical msgId and seq after older page prepend.
        expect(pushedOps, hasLength(4));
        expect(
          [for (final op in pushedOps) (op['payload'] as Map)['seq']],
          [100, 101, 200, 201],
        );
        expect(
          [for (final op in pushedOps.sublist(2)) (op['payload'] as Map)['id']],
          tailIds,
        );
      },
    );
  });
}

typedef _AsyncFakeRouteHandler =
    Future<({int statusCode, Object payload})> Function(
      String method,
      Uri uri,
      Map<String, String> headers,
      Object? body,
    );

class _AsyncFakeRequest implements HttpClientRequest {
  _AsyncFakeRequest(this.method, this.uri, this.handler);

  @override
  final String method;
  @override
  final Uri uri;
  final _AsyncFakeRouteHandler handler;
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
    final res = await handler(method, uri, Map.of(headers.map), decoded);
    return _FakeResponse(res.statusCode, utf8.encode(jsonEncode(res.payload)));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _AsyncFakeHttpClient implements HttpClient {
  _AsyncFakeHttpClient(this.handler);

  final _AsyncFakeRouteHandler handler;

  @override
  Duration? connectionTimeout;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async =>
      _AsyncFakeRequest(method, url, handler);

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
