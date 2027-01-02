import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/chat/attachments.dart';
import 'package:agy_client/ui/pages/chat/candidates.dart';
import 'package:agy_client/ui/pages/chat/timeline_index.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/chat_step_card.dart';
import 'package:agy_client/ui/widgets/composer_popovers.dart';
import 'package:agy_client/ui/widgets/file_icon.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _CloudBackend extends FakeNativeBackend {
  _CloudBackend() : super(serverState: 'running');

  Object? listEnvironmentsError;
  List<Map<String, dynamic>> environments = const [];
  bool authValid = true;
  int listEnvironmentsCalls = 0;
  final List<(String method, Map<String, dynamic> body)> rpcCalls = [];
  final List<(String id, String method, Map<String, dynamic> body)>
  streamCalls = [];
  final Map<String, List<Map<String, dynamic>>> stepsById = {};
  final Map<String, String> stepsErrorById = {};
  final Map<String, String> readFileBase64ByUri = {};
  final Map<String, List<String>> readFileChunksByUri = {};
  final Map<String, String> readFileErrorByUri = {};
  final Map<String, String> vcsContentBase64ByKey = {};
  final Map<String, List<Map<String, dynamic>>> readDirEntriesByUri = {};
  List<Map<String, dynamic>> searchFilesResults = const [];
  int _cascadeSeq = 0;

  @override
  void startStream(
    String streamId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    streamCalls.add((streamId, method, Map<String, dynamic>.from(body)));
    super.startStream(streamId, service, method, body);
  }

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    rpcCalls.add((method, Map<String, dynamic>.from(body)));
    void respond({
      required bool ok,
      Map<String, dynamic> data = const {},
      String? error,
    }) {
      scheduleMicrotask(() {
        enqueueEvent(
          CoreEvent(
            type: 'rpcResult',
            raw: {
              'requestId': requestId,
              'ok': ok,
              if (ok) 'data': data,
              if (!ok) 'error': error ?? 'rpc failed',
            },
          ),
        );
      });
    }

    switch (method) {
      case 'GetAuthStatus':
        respond(
          ok: true,
          data: {
            'authResult': {'hasValidAuth': authValid},
          },
        );
        return;
      case 'GetCascadeModelConfigData':
        respond(
          ok: true,
          data: {
            'clientModelConfigs': [
              {
                'label': 'Gemini Neon (High)',
                'modelOrAlias': {'model': 'MODEL_PLACEHOLDER_M37'},
                'isRecommended': true,
              },
              {
                'label': 'Orchestrator (Neon)',
                'modelOrAlias': {'model': 'MODEL_ORCHESTRATOR_NEON'},
              },
            ],
          },
        );
        return;
      case 'ListEnvironments':
        listEnvironmentsCalls++;
        if (listEnvironmentsError != null) {
          respond(ok: false, error: listEnvironmentsError.toString());
          return;
        }
        respond(ok: true, data: {'environments': environments});
        return;
      case 'StartCascade':
        final id = 'cloud-conv-${++_cascadeSeq}';
        respond(ok: true, data: {'cascadeId': id});
        return;
      case 'WarmUpEnvironment':
        respond(ok: true, data: const {});
        return;
      case 'GetCascadeTrajectorySteps':
        final cid = body['cascadeId']?.toString() ?? '';
        final err = stepsErrorById[cid];
        if (err != null) {
          respond(ok: false, error: err);
          return;
        }
        respond(
          ok: true,
          data: {'steps': stepsById[cid] ?? const []},
        );
        return;
      case 'ReadFile':
        final uri = body['uri']?.toString() ?? '';
        final err = readFileErrorByUri[uri];
        if (err != null) {
          respond(ok: false, error: err);
          return;
        }
        final chunks = readFileChunksByUri[uri];
        if (chunks != null && chunks.isNotEmpty) {
          final offset = (body['offset'] as num?)?.toInt() ?? 0;
          var cursor = 0;
          for (var i = 0; i < chunks.length; i++) {
            final bytes = utf8.encode(chunks[i]);
            if (cursor == offset) {
              respond(
                ok: true,
                data: {
                  'content': base64Encode(bytes),
                  'truncated': i + 1 < chunks.length,
                },
              );
              return;
            }
            cursor += bytes.length;
          }
          respond(ok: true, data: {'content': '', 'truncated': false});
          return;
        }
        final b64 = readFileBase64ByUri[uri];
        if (b64 != null) {
          respond(ok: true, data: {'content': b64});
        } else {
          respond(ok: false, error: 'not found: $uri');
        }
        return;
      case 'ReadDir':
        final uri = body['uri']?.toString() ?? '';
        respond(
          ok: true,
          data: {'entries': readDirEntriesByUri[uri] ?? const []},
        );
        return;
      case 'SearchFiles':
        respond(
          ok: true,
          data: {'results': searchFilesResults},
        );
        return;
      case 'GetVersionControlFileContent':
        final uri = body['uri']?.toString() ?? '';
        final key = body['staged'] == true
            ? 'staged:$uri'
            : '${body['commitId'] ?? ''}:$uri';
        final b64 = vcsContentBase64ByKey[key];
        if (b64 != null) {
          respond(ok: true, data: {'content': b64});
        } else {
          respond(ok: false, error: 'not_found: $key');
        }
        return;
      default:
        respond(ok: true, data: const {});
        return;
    }
  }
}

Future<T> _pumpFuture<T>(WidgetTester tester, Future<T> future) async {
  T? value;
  Object? error;
  StackTrace? stack;
  var done = false;
  unawaited(
    future.then(
      (v) {
        value = v;
        done = true;
      },
      onError: (Object e, StackTrace st) {
        error = e;
        stack = st;
        done = true;
      },
    ),
  );
  for (var i = 0; i < 60 && !done; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
  if (!done) {
    throw TestFailure('Future did not complete within 3s');
  }
  if (error != null) {
    Error.throwWithStackTrace(error!, stack!);
  }
  return value as T;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('CloudEnvironmentInfo parses both Capsule and ACE providers', () {
    final capsule = CloudEnvironmentInfo.fromJson({
      'capsule': {
        'capsuleId': 'cpl-abc123',
        'tags': ['gpu', 'linux'],
      },
      'isDefault': true,
      'connectionState': 'CONNECTED',
    });
    expect(capsule.isCapsule, isTrue);
    expect(capsule.isAce, isFalse);
    expect(capsule.capsuleId, 'cpl-abc123');
    expect(capsule.tags, ['gpu', 'linux']);
    expect(capsule.isDefault, isTrue);
    expect(capsule.displayLabel, 'cpl-abc123');

    final ace = CloudEnvironmentInfo.fromJson({
      'ace': <String, dynamic>{},
      'isDefault': false,
      'connectionState': 'READY',
    });
    expect(ace.isAce, isTrue);
    expect(ace.isCapsule, isFalse);
    expect(ace.capsuleId, isEmpty);
    expect(ace.displayLabel, 'ACE Cloud');
  });

  testWidgets(
    'empty ListEnvironments response enables on-demand ACE Cloud mode in UI and StartCascade',
    (tester) async {
      final backend = _CloudBackend()..environments = const [];
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);

      await _pumpFuture(tester, ctrl.initialize());
      await _pumpFuture(tester, ctrl.refreshCloudEnvironments());

      expect(ctrl.cloudEnvironments, isEmpty);
      expect(ctrl.cloudUnavailableReason, isNull);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: EnvironmentPickerButton(
                isCloud: ctrl.isCloudMode,
                cloudAvailable:
                    ctrl.cloudAvailable && ctrl.cloudUnavailableReason == null,
                cloudUnavailableReason: ctrl.cloudUnavailableReason,
                onSelected: ctrl.setExecutionMode,
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('This Computer'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Remote'));
      await tester.pumpAndSettle();
      expect(ctrl.isCloudMode, isTrue);

      const cloudProj = ProjectItem(
        id: 'cloud-proj-1',
        name: 'Cloud App',
        isCloud: true,
      );
      ctrl.setDraftProject(cloudProj);
      backend.rpcCalls.clear();

      final id = await _pumpFuture(tester, ctrl.createNewConversation());
      expect(id, isNotNull);

      final startCall = backend.rpcCalls.firstWhere(
        (c) => c.$1 == 'StartCascade',
      );
      expect(startCall.$2['backend'], 'BACKEND_TYPE_REMOTE_AICODE');
      expect(startCall.$2['cloudOptions'], {
        'environmentType': 'ENVIRONMENT_TYPE_ACE',
      });
      expect(startCall.$2['projectEnvConfig'], {'projectId': 'cloud-proj-1'});

      final warmupCall = backend.rpcCalls.firstWhere(
        (c) => c.$1 == 'WarmUpEnvironment',
      );
      expect(warmupCall.$2, {'cascadeId': id, 'projectId': 'cloud-proj-1'});
    },
  );

  testWidgets(
    'StartCascade chooses Capsule when default Capsule exists and ACE when default is ACE',
    (tester) async {
      final backend = _CloudBackend()
        ..environments = [
          {
            'ace': <String, dynamic>{},
            'isDefault': false,
          },
          {
            'capsule': {'capsuleId': 'cpl-default-1'},
            'isDefault': true,
          },
        ];
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);

      await _pumpFuture(tester, ctrl.initialize());
      await _pumpFuture(tester, ctrl.refreshCloudEnvironments());
      expect(ctrl.cloudEnvironments.length, 2);
      expect(ctrl.cloudUnavailableReason, isNull);

      ctrl.setExecutionMode('cloud');
      backend.rpcCalls.clear();
      await _pumpFuture(tester, ctrl.createNewConversation());
      final capsuleStart = backend.rpcCalls.firstWhere(
        (c) => c.$1 == 'StartCascade',
      );
      expect(capsuleStart.$2['cloudOptions'], {
        'environmentType': 'ENVIRONMENT_TYPE_CAPSULE',
        'capsuleId': 'cpl-default-1',
      });

      // Now flip default to ACE: must send ENVIRONMENT_TYPE_ACE, never empty capsuleId.
      backend.environments = [
        {
          'ace': <String, dynamic>{},
          'isDefault': true,
        },
        {
          'capsule': {'capsuleId': 'cpl-secondary'},
          'isDefault': false,
        },
      ];
      await _pumpFuture(tester, ctrl.refreshCloudEnvironments());
      backend.rpcCalls.clear();
      await _pumpFuture(tester, ctrl.createNewConversation());
      final aceStart = backend.rpcCalls.firstWhere(
        (c) => c.$1 == 'StartCascade',
      );
      expect(aceStart.$2['cloudOptions'], {
        'environmentType': 'ENVIRONMENT_TYPE_ACE',
      });
    },
  );

  testWidgets(
    'refreshCloudEnvironments maps error reasons and recovers automatically after auth succeeds',
    (tester) async {
      final backend = _CloudBackend()
        ..authValid = false
        ..listEnvironmentsError =
            'failed_precondition: cloud conversations are not enabled for this user (REMOTE_AGENT_NOT_AVAILABLE)';
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);

      await _pumpFuture(tester, ctrl.initialize());
      await _pumpFuture(tester, ctrl.refreshAuthAndProfile());
      await _pumpFuture(tester, ctrl.refreshCloudEnvironments());
      expect(
        ctrl.cloudUnavailableReason,
        'Cloud sandboxes are not enabled for this account.',
      );

      // Auth becomes valid and ListEnvironments succeeds -> cloudUnavailableReason clears.
      backend.authValid = true;
      backend.listEnvironmentsError = null;
      backend.environments = const [];
      await _pumpFuture(tester, ctrl.refreshAuthAndProfile());
      await tester.pump(const Duration(milliseconds: 100));
      expect(ctrl.cloudUnavailableReason, isNull);

      backend.listEnvironmentsError = 'unauthenticated: login required';
      await _pumpFuture(tester, ctrl.refreshCloudEnvironments());
      expect(
        ctrl.cloudUnavailableReason,
        'Sign in with an eligible account to use Cloud sandboxes.',
      );
    },
  );

  testWidgets(
    'switching execution mode clears incompatible draftProject while keeping typed draft text',
    (tester) async {
      final backend = _CloudBackend();
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);

      await _pumpFuture(tester, ctrl.initialize());
      const localProj = ProjectItem(
        id: 'local-proj-1',
        name: 'Local Repo',
        workspaceUris: ['file:///tmp/local-repo'],
        isCloud: false,
      );
      const cloudProj = ProjectItem(
        id: 'cloud-proj-1',
        name: 'Cloud Sandbox',
        isCloud: true,
      );

      ctrl.setDraftProject(localProj);
      ctrl.setDraftText(null, 'deploy fix');
      expect(ctrl.isCloudMode, isFalse);
      expect(ctrl.draftProject?.id, 'local-proj-1');

      ctrl.setExecutionMode('cloud');
      expect(ctrl.isCloudMode, isTrue);
      expect(ctrl.draftProject, isNull);
      expect(ctrl.getDraftText(null), 'deploy fix');

      ctrl.setDraftProject(cloudProj);
      expect(ctrl.isCloudMode, isTrue);
      expect(ctrl.draftProject?.id, 'cloud-proj-1');

      ctrl.setDraftProject(localProj);
      expect(ctrl.isCloudMode, isFalse);
      expect(ctrl.draftProject?.id, 'local-proj-1');
    },
  );

  testWidgets(
    'lagging Cloud GetCascadeTrajectorySteps during an active turn keeps streamed user message visible',
    (tester) async {
      Map<String, dynamic> userStep(String text) => {
        'type': 'CORTEX_STEP_TYPE_USER_INPUT',
        'status': 'CORTEX_STEP_STATUS_DONE',
        'userInput': {
          'items': [
            {'text': text},
          ],
        },
      };
      Map<String, dynamic> replyStep(String text) => {
        'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
        'status': 'CORTEX_STEP_STATUS_DONE',
        'plannerResponse': {'response': text},
      };

      final backend = _CloudBackend();
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);

      await _pumpFuture(tester, ctrl.initialize());
      ctrl.setExecutionMode('cloud');
      final id = await _pumpFuture(tester, ctrl.createNewConversation());
      expect(id, isNotNull);

      // Turn 1 persisted in Cloud snapshot.
      backend.stepsById[id!] = [userStep('run fastfetch'), replyStep('done')];
      await _pumpFuture(tester, ctrl.selectConversation(id));
      expect(ctrl.activeSteps.map((s) => s.text), ['run fastfetch', 'done']);

      // User sends Turn 2 while Cloud snapshot still only has Turn 1 (2 steps).
      await _pumpFuture(tester, ctrl.sendMessage('can it run doom?'));
      expect(
        ctrl.activeSteps.map((s) => s.text),
        ['run fastfetch', 'done', 'can it run doom?'],
      );

      // StreamAgentStateUpdates confirms step 2 (userInput) and marks RUNNING.
      backend.enqueueEvent(
        CoreEvent(
          type: 'streamMessage',
          raw: {
            'streamId': 'agent_state',
            'payload': {
              'update': {
                'conversationId': id,
                'status': 'CASCADE_RUN_STATUS_RUNNING',
                'mainTrajectoryUpdate': {
                  'fullyIdle': false,
                  'stepsUpdate': {
                    'indices': [2],
                    'steps': [userStep('can it run doom?')],
                  },
                },
              },
            },
          },
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));
      expect(ctrl.activeIsRunning, isTrue);
      expect(
        ctrl.activeSteps.map((s) => s.text),
        ['run fastfetch', 'done', 'can it run doom?'],
      );

      // Advance past the 5s Cloud sync timer while GetCascadeTrajectorySteps still lags
      // behind with only Turn 1 (length 2). Step 2 MUST NOT vanish!
      backend.rpcCalls.clear();
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      expect(
        backend.rpcCalls.any((c) => c.$1 == 'GetCascadeTrajectorySteps'),
        isTrue,
      );
      expect(
        ctrl.activeSteps.map((s) => s.text),
        ['run fastfetch', 'done', 'can it run doom?'],
      );

      // Once Cloud finishes and persists Turn 2, transition to idle hydrates final reply.
      backend.stepsById[id] = [
        userStep('run fastfetch'),
        replyStep('done'),
        userStep('can it run doom?'),
        replyStep('Yes, doom.html is ready.'),
      ];
      backend.enqueueEvent(
        CoreEvent(
          type: 'streamMessage',
          raw: {
            'streamId': 'agent_state',
            'payload': {
              'update': {
                'conversationId': id,
                'status': 'CASCADE_RUN_STATUS_IDLE',
                'mainTrajectoryUpdate': {'fullyIdle': true},
              },
            },
          },
        ),
      );
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(ctrl.activeIsRunning, isFalse);
      expect(
        ctrl.activeSteps.map((s) => s.text),
        [
          'run fastfetch',
          'done',
          'can it run doom?',
          'Yes, doom.html is ready.',
        ],
      );
    },
  );

  testWidgets(
    'stale Cloud snapshot after idle preserves streamed messages and retries until caught up',
    (tester) async {
      Map<String, dynamic> userStep(String text) => {
        'type': 'CORTEX_STEP_TYPE_USER_INPUT',
        'status': 'CORTEX_STEP_STATUS_DONE',
        'userInput': {
          'items': [
            {'text': text},
          ],
        },
      };
      Map<String, dynamic> replyStep(String text) => {
        'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
        'status': 'CORTEX_STEP_STATUS_DONE',
        'plannerResponse': {'response': text},
      };

      final backend = _CloudBackend();
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);

      await _pumpFuture(tester, ctrl.initialize());
      ctrl.setExecutionMode('cloud');
      final id = await _pumpFuture(tester, ctrl.createNewConversation());
      expect(id, isNotNull);

      backend.stepsById[id!] = [userStep('turn 1'), replyStep('reply 1')];
      await _pumpFuture(tester, ctrl.selectConversation(id));

      await _pumpFuture(tester, ctrl.sendMessage('turn 2'));
      backend.enqueueEvent(
        CoreEvent(
          type: 'streamMessage',
          raw: {
            'streamId': 'agent_state',
            'payload': {
              'update': {
                'conversationId': id,
                'status': 'CASCADE_RUN_STATUS_RUNNING',
                'mainTrajectoryUpdate': {
                  'fullyIdle': false,
                  'stepsUpdate': {
                    'indices': [2],
                    'steps': [userStep('turn 2')],
                  },
                },
              },
            },
          },
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));

      // Transition to idle while Cloud GetCascadeTrajectorySteps is STILL stale (length 2).
      backend.rpcCalls.clear();
      backend.enqueueEvent(
        CoreEvent(
          type: 'streamMessage',
          raw: {
            'streamId': 'agent_state',
            'payload': {
              'update': {
                'conversationId': id,
                'status': 'CASCADE_RUN_STATUS_IDLE',
                'mainTrajectoryUpdate': {'fullyIdle': true},
              },
            },
          },
        ),
      );
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(ctrl.activeIsRunning, isFalse);
      // Stale snapshot after idle must NOT delete streamed step #2.
      expect(
        ctrl.activeSteps.map((s) => s.text),
        ['turn 1', 'reply 1', 'turn 2'],
      );
      final initialSyncCalls = backend.rpcCalls
          .where((c) => c.$1 == 'GetCascadeTrajectorySteps')
          .length;
      expect(initialSyncCalls, greaterThanOrEqualTo(1));

      // Now Cloud persists the completed turn before the 1s idle retry fires.
      backend.stepsById[id] = [
        userStep('turn 1'),
        replyStep('reply 1'),
        userStep('turn 2'),
        replyStep('reply 2'),
      ];
      for (var i = 0; i < 15; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(
        backend.rpcCalls
            .where((c) => c.$1 == 'GetCascadeTrajectorySteps')
            .length,
        greaterThan(initialSyncCalls),
      );
      expect(
        ctrl.activeSteps.map((s) => s.text),
        ['turn 1', 'reply 1', 'turn 2', 'reply 2'],
      );
    },
  );

  testWidgets(
    'same-length stale Cloud snapshot after idle keeps completed reply and retries until caught up',
    (tester) async {
      Map<String, dynamic> userStep(String text) => {
        'type': 'CORTEX_STEP_TYPE_USER_INPUT',
        'status': 'CORTEX_STEP_STATUS_DONE',
        'userInput': {
          'items': [
            {'text': text},
          ],
        },
      };
      Map<String, dynamic> replyStep(
        String text, {
        String status = 'CORTEX_STEP_STATUS_DONE',
      }) => {
        'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
        'status': status,
        'plannerResponse': {'response': text},
      };

      final backend = _CloudBackend();
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);

      await _pumpFuture(tester, ctrl.initialize());
      ctrl.setExecutionMode('cloud');
      final id = await _pumpFuture(tester, ctrl.createNewConversation());
      expect(id, isNotNull);

      backend.stepsById[id!] = [userStep('turn 1'), replyStep('reply 1')];
      await _pumpFuture(tester, ctrl.selectConversation(id));

      await _pumpFuture(tester, ctrl.sendMessage('turn 2'));
      backend.enqueueEvent(
        CoreEvent(
          type: 'streamMessage',
          raw: {
            'streamId': 'agent_state',
            'payload': {
              'update': {
                'conversationId': id,
                'status': 'CASCADE_RUN_STATUS_RUNNING',
                'mainTrajectoryUpdate': {
                  'fullyIdle': false,
                  'stepsUpdate': {
                    'indices': [2, 3],
                    'steps': [
                      userStep('turn 2'),
                      replyStep('Full streamed reply for turn 2.'),
                    ],
                  },
                },
              },
            },
          },
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));

      // Snapshot has the SAME length (4) but step 3 is stale/partial.
      backend.stepsById[id] = [
        userStep('turn 1'),
        replyStep('reply 1'),
        userStep('turn 2'),
        replyStep('Full ', status: 'CORTEX_STEP_STATUS_RUNNING'),
      ];
      backend.rpcCalls.clear();

      backend.enqueueEvent(
        CoreEvent(
          type: 'streamMessage',
          raw: {
            'streamId': 'agent_state',
            'payload': {
              'update': {
                'conversationId': id,
                'status': 'CASCADE_RUN_STATUS_IDLE',
                'mainTrajectoryUpdate': {'fullyIdle': true},
              },
            },
          },
        ),
      );
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }

      // Must NOT regress the completed reply to partial text.
      expect(
        ctrl.activeSteps.map((s) => s.text),
        ['turn 1', 'reply 1', 'turn 2', 'Full streamed reply for turn 2.'],
      );
      final initialSyncCalls = backend.rpcCalls
          .where((c) => c.$1 == 'GetCascadeTrajectorySteps')
          .length;
      expect(initialSyncCalls, greaterThanOrEqualTo(1));

      // Cloud persists the final reply before the 1s retry triggers.
      backend.stepsById[id] = [
        userStep('turn 1'),
        replyStep('reply 1'),
        userStep('turn 2'),
        replyStep('Full streamed reply for turn 2. (final)'),
      ];
      for (var i = 0; i < 15; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }

      expect(
        backend.rpcCalls
            .where((c) => c.$1 == 'GetCascadeTrajectorySteps')
            .length,
        greaterThan(initialSyncCalls),
      );
      expect(
        ctrl.activeSteps.map((s) => s.text),
        [
          'turn 1',
          'reply 1',
          'turn 2',
          'Full streamed reply for turn 2. (final)',
        ],
      );
    },
  );

  testWidgets(
    'Cloud conversation rejects /btw cleanly without calling StartCascade and isolates file tree + ReadFile with conversationId',
    (tester) async {
      // Valid 1x1 transparent PNG.
      const tinyPngBase64 =
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=';
      final backend = _CloudBackend()
        ..readFileBase64ByUri['file:///home/antigravity/yandex-port/omnibox.patch'] =
            base64Encode(utf8.encode('diff --git a/a b/a\n'))
        ..readFileBase64ByUri['file:///home/antigravity/pasted_image.png'] =
            tinyPngBase64
        ..readDirEntriesByUri['file:///home/antigravity'] = [
          {
            'uri': 'file:///home/antigravity/yandex-port',
            'fileType': 'FILE_TYPE_DIRECTORY',
          },
          {
            'uri': 'file:///home/antigravity/pasted_image.png',
            'fileType': 'FILE_TYPE_FILE',
          },
        ];
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);

      await _pumpFuture(tester, ctrl.initialize());
      // Pretend a foreign local workspace ('raltch') was open previously.
      ctrl.updateClientSettings(
        ctrl.settings.copyWith(
          activeWorkspaceUri: 'file:///D:/Progs/Github/raltch',
        ),
      );
      ctrl.setExecutionMode('cloud');
      final cloudId = await _pumpFuture(tester, ctrl.createNewConversation());
      expect(cloudId, isNotNull);
      await _pumpFuture(tester, ctrl.selectConversation(cloudId!));

      // 1. /btw side question in Cloud returns false with clear error and does NOT call StartCascade.
      backend.rpcCalls.clear();
      final ok = await _pumpFuture(tester, ctrl.askSideQuestion('how long?'));
      expect(ok, isFalse);
      expect(
        ctrl.lastError,
        'Side questions (/btw) are not supported in Cloud conversations.',
      );
      expect(
        backend.rpcCalls.where((c) => c.$1 == 'StartCascade'),
        isEmpty,
      );

      // 2. Opening a Cloud text file sends ReadFile with conversationId.
      backend.rpcCalls.clear();
      await _pumpFuture(
        tester,
        ctrl.openFile('file:///home/antigravity/yandex-port/omnibox.patch'),
      );
      final textRead = backend.rpcCalls.firstWhere((c) => c.$1 == 'ReadFile');
      expect(textRead.$2['conversationId'], cloudId);
      expect(ctrl.openedFileContent, 'diff --git a/a b/a\n');

      // 3. Opening a Cloud image sends ReadFile with conversationId and stores image bytes for Image.memory.
      backend.rpcCalls.clear();
      await _pumpFuture(
        tester,
        ctrl.openFile('file:///home/antigravity/pasted_image.png'),
      );
      final imgRead = backend.rpcCalls.firstWhere((c) => c.$1 == 'ReadFile');
      expect(imgRead.$2['conversationId'], cloudId);
      expect(ctrl.openedFileBase, isNotNull);
      expect(ctrl.openedFileBase, isNotEmpty);

      // 4. Files inspector in Cloud renders the Cloud tree (NOT foreign 'raltch')
      //    and renders the Cloud PNG via Image.memory instead of failing Image.file.
      backend.rpcCalls.clear();
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildAgyTheme(
            seedColor: Colors.blue,
            brightness: Brightness.dark,
          ),
          home: Scaffold(
            body: InspectorPanel(
              controller: ctrl,
              activeTab: InspectorTab.files,
              onTabChanged: (_) {},
              onClose: () {},
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      final cloudReadDirs = backend.rpcCalls
          .where((c) => c.$1 == 'ReadDir')
          .toList();
      expect(cloudReadDirs, isNotEmpty);
      expect(cloudReadDirs.first.$2['uri'], 'file:///home/antigravity');
      expect(cloudReadDirs.first.$2['conversationId'], cloudId);
      expect(find.text('raltch'), findsNothing);
      expect(find.text('yandex-port'), findsOneWidget);
      expect(find.text('Unable to load image.'), findsNothing);
      final imageWidget = tester.widget<Image>(find.byType(Image).first);
      expect(imageWidget.image, isA<ResizeImage>());
      expect(
        (imageWidget.image as ResizeImage).imageProvider,
        isA<MemoryImage>(),
      );
    },
  );

  testWidgets(
    'freshly created Cloud conversation ignores transient trajectory not-found error on initial select',
    (tester) async {
      final backend = _CloudBackend()
        ..stepsErrorById['cloud-conv-1'] =
            'internal: failed to load trajectory cloud-conv-1: trajectory cloud-conv-1 not found in any store: file does not exist';
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);

      await _pumpFuture(tester, ctrl.initialize());
      ctrl.setExecutionMode('cloud');
      final cloudId = await _pumpFuture(tester, ctrl.createNewConversation());
      expect(cloudId, 'cloud-conv-1');
      await tester.pump(const Duration(milliseconds: 100));

      // Fresh StartCascade must NOT show a red 'Failed to load conversation history' banner.
      expect(ctrl.lastError, isNull);
      expect(ctrl.activeCascadeId, 'cloud-conv-1');
      expect(ctrl.loadingConversation, isFalse);
    },
  );

  testWidgets(
    'Cloud VCS/Git switches WatchVersionControlState and sends conversationId + uris for stage, commit, push, discard, and diff',
    (tester) async {
      final backend = _CloudBackend()
        ..vcsContentBase64ByKey['staged:file:///home/antigravity/src/app.dart'] =
            base64Encode(utf8.encode('old\n'))
        ..readFileBase64ByUri['file:///home/antigravity/src/app.dart'] =
            base64Encode(utf8.encode('new\n'));
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);

      await _pumpFuture(tester, ctrl.initialize());
      ctrl.updateClientSettings(
        ctrl.settings.copyWith(
          activeWorkspaceUri: 'file:///D:/Progs/Github/raltch',
        ),
      );
      ctrl.setExecutionMode('cloud');
      final cloudId = await _pumpFuture(tester, ctrl.createNewConversation());
      expect(cloudId, isNotNull);
      await _pumpFuture(tester, ctrl.selectConversation(cloudId!));

      final vcsWatch = backend.streamCalls.lastWhere(
        (s) => s.$2 == 'WatchVersionControlState',
      );
      expect(vcsWatch.$3['workspaceUri'], 'file:///home/antigravity');
      expect(vcsWatch.$3['conversationId'], cloudId);

      // Push VCS event from cloudproxy into the active stream.
      backend.enqueueEvent(
        CoreEvent(
          type: 'streamMessage',
          raw: {
            'streamId': vcsWatch.$1,
            'payload': {
              'environmentState': 'ENVIRONMENT_STATE_STOPPED',
              'state': {
                'vcsType': 'VCS_TYPE_GIT',
                'currentRef': 'main',
                'repoPath': '/home/antigravity',
                'workingDirectoryChanges': [
                  {
                    'uri': 'file:///home/antigravity/src/app.dart',
                    'path': 'src/app.dart',
                    'status': 'M',
                  },
                ],
              },
            },
          },
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));
      expect(ctrl.vcsState.currentRef, 'main');
      expect(ctrl.vcsState.isEnvironmentStopped, isTrue);
      expect(ctrl.vcsState.workingChanges.single.uri,
          'file:///home/antigravity/src/app.dart');

      // Stage, commit, push, discard, and inline diff must all use RPC with conversationId + uris.
      backend.rpcCalls.clear();
      expect(
        await _pumpFuture(
          tester,
          ctrl.gitStage('src/app.dart', snapshot: ctrl.vcsState),
        ),
        isTrue,
      );
      final stageCall = backend.rpcCalls.firstWhere((c) => c.$1 == 'GitStage');
      expect(stageCall.$2['workspaceUri'], 'file:///home/antigravity');
      expect(stageCall.$2['conversationId'], cloudId);
      expect(stageCall.$2['uris'], ['file:///home/antigravity/src/app.dart']);
      expect(stageCall.$2.containsKey('paths'), isFalse);

      expect(await _pumpFuture(tester, ctrl.gitCommit('feat: cloud')), isTrue);
      final commitCall =
          backend.rpcCalls.firstWhere((c) => c.$1 == 'GitCommit');
      expect(commitCall.$2['workspaceUri'], 'file:///home/antigravity');
      expect(commitCall.$2['conversationId'], cloudId);
      expect(commitCall.$2['message'], 'feat: cloud');

      final pushRes = await _pumpFuture(tester, ctrl.gitPush());
      expect(pushRes.ok, isTrue);
      final pushCall = backend.rpcCalls.firstWhere((c) => c.$1 == 'GitPush');
      expect(pushCall.$2['workspaceUri'], 'file:///home/antigravity');
      expect(pushCall.$2['conversationId'], cloudId);

      final discardRes = await _pumpFuture(
        tester,
        ctrl.gitDiscardFile(
          'src/app.dart',
          snapshot: ctrl.vcsState,
          confirmDiscard: () async => true,
        ),
      );
      expect(discardRes.ok, isTrue);
      final discardCall =
          backend.rpcCalls.firstWhere((c) => c.$1 == 'GitDiscard');
      expect(discardCall.$2['workspaceUri'], 'file:///home/antigravity');
      expect(discardCall.$2['conversationId'], cloudId);
      expect(discardCall.$2['uris'], ['file:///home/antigravity/src/app.dart']);
      expect(discardCall.$2['unstagedOnly'], isTrue);

      final diff = await _pumpFuture(
        tester,
        ctrl.gitChangeDiff(ctrl.vcsState, ctrl.vcsState.workingChanges.single),
      );
      expect(diff, isNotNull);
      expect(utf8.decode(diff!.original!), 'old\n');
      expect(utf8.decode(diff.modified!), 'new\n');
      final vcsContentCall = backend.rpcCalls.firstWhere(
        (c) => c.$1 == 'GetVersionControlFileContent',
      );
      expect(vcsContentCall.$2['conversationId'], cloudId);
      expect(vcsContentCall.$2['staged'], isTrue);

      // Local-only git actions must not touch the foreign local workspace.
      expect(await _pumpFuture(tester, ctrl.gitListBranches()), isEmpty);
      expect((await _pumpFuture(tester, ctrl.gitFetch())).ok, isFalse);
    },
  );

  testWidgets(
    'Cloud SearchFiles sends conversationId + Cloud workspaceUri and parses absoluteUri results',
    (tester) async {
      final backend = _CloudBackend()
        ..searchFilesResults = [
          {
            'absoluteUri': 'file:///home/antigravity/yandex-port/omnibox.patch',
            'workspaceUrisToRelativePaths': {
              'file:///home/antigravity': 'yandex-port/omnibox.patch',
            },
          },
        ];
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);

      await _pumpFuture(tester, ctrl.initialize());
      ctrl.updateClientSettings(
        ctrl.settings.copyWith(
          activeWorkspaceUri: 'file:///D:/Progs/Github/raltch',
        ),
      );
      ctrl.setExecutionMode('cloud');
      final cloudId = await _pumpFuture(tester, ctrl.createNewConversation());
      expect(cloudId, isNotNull);
      await _pumpFuture(tester, ctrl.selectConversation(cloudId!));

      backend.rpcCalls.clear();
      await _pumpFuture(tester, ctrl.searchFilesInWorkspace('omnibox'));

      final call = backend.rpcCalls.firstWhere((c) => c.$1 == 'SearchFiles');
      expect(call.$2['workspaceUri'], 'file:///home/antigravity');
      expect(call.$2['conversationId'], cloudId);
      expect(call.$2['query'], 'omnibox');
      expect(ctrl.searchResults, [
        'file:///home/antigravity/yandex-port/omnibox.patch',
      ]);
    },
  );

  testWidgets(
    'Cloud files are read-only, binary previews hide local actions, and Review revert refuses local FS writes',
    (tester) async {
      final backend = _CloudBackend()
        ..readFileBase64ByUri['file:///home/antigravity/notes.txt'] =
            base64Encode(utf8.encode('hello cloud\n'))
        ..readDirEntriesByUri['file:///home/antigravity'] = [
          {
            'uri': 'file:///home/antigravity/notes.txt',
            'fileType': 'FILE_TYPE_FILE',
          },
          {
            'uri': 'file:///home/antigravity/setup.exe',
            'fileType': 'FILE_TYPE_FILE',
          },
        ];
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);

      await _pumpFuture(tester, ctrl.initialize());
      ctrl.setExecutionMode('cloud');
      final cloudId = await _pumpFuture(tester, ctrl.createNewConversation());
      expect(cloudId, isNotNull);
      await _pumpFuture(tester, ctrl.selectConversation(cloudId!));

      await _pumpFuture(
        tester,
        ctrl.openFile('file:///home/antigravity/notes.txt'),
      );
      expect(ctrl.openedFileReadOnly, isTrue);

      backend.rpcCalls.clear();
      ctrl.updateOpenedFileContent('mutated');
      expect(ctrl.openedFileContent, 'hello cloud\n');
      expect(ctrl.openedFileDirty, isFalse);
      await _pumpFuture(tester, ctrl.saveOpenedFile());
      expect(backend.rpcCalls.where((c) => c.$1 == 'WriteFile'), isEmpty);

      // Review revert in Cloud must fail cleanly without touching the local FS.
      final reverted = await _pumpFuture(
        tester,
        ctrl.revertFileDiff(
          const FileDiffItem(
            uri: 'file:///home/antigravity/notes.txt',
            originalContent: 'old',
            modifiedContent: 'new',
          ),
        ),
      );
      expect(reverted, isFalse);
      expect(
        ctrl.lastError,
        'Reverting file diffs is not supported in remote conversations.',
      );

      // Binary preview in Cloud must not show local Reveal/Open buttons, and text files must not show Edit.
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildAgyTheme(
            seedColor: Colors.blue,
            brightness: Brightness.dark,
          ),
          home: Scaffold(
            body: InspectorPanel(
              controller: ctrl,
              activeTab: InspectorTab.files,
              onTabChanged: (_) {},
              onClose: () {},
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('Edit'), findsNothing);

      await _pumpFuture(
        tester,
        ctrl.openFile('file:///home/antigravity/setup.exe'),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('Reveal in File Manager'), findsNothing);
      expect(find.text('Open Externally'), findsNothing);
    },
  );

  testWidgets(
    'Cloud terminals omit foreign local workspaceUri and GetSlashCommands includes cascadeId without local workspaceUris',
    (tester) async {
      final backend = _CloudBackend();
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);

      await _pumpFuture(tester, ctrl.initialize());
      await _pumpFuture(tester, ctrl.refreshModels());
      ctrl.updateClientSettings(
        ctrl.settings.copyWith(
          activeWorkspaceUri: 'file:///D:/Progs/Github/raltch',
        ),
      );
      ctrl.setExecutionMode('cloud');
      final cloudId = await _pumpFuture(tester, ctrl.createNewConversation());
      expect(cloudId, isNotNull);
      await _pumpFuture(tester, ctrl.selectConversation(cloudId!));

      backend.rpcCalls.clear();
      await _pumpFuture(tester, ctrl.refreshTerminals());
      await _pumpFuture(tester, ctrl.createTerminal());
      await _pumpFuture(tester, ctrl.refreshSlashCommands(force: true));

      final listTerm =
          backend.rpcCalls.firstWhere((c) => c.$1 == 'ListTerminals');
      expect(listTerm.$2['conversationId'], cloudId);
      expect(listTerm.$2.containsKey('workspaceUri'), isFalse);

      final createTerm =
          backend.rpcCalls.firstWhere((c) => c.$1 == 'CreateTerminal');
      expect(createTerm.$2['conversationId'], cloudId);
      expect(createTerm.$2.containsKey('workspaceUri'), isFalse);

      final slashCall =
          backend.rpcCalls.firstWhere((c) => c.$1 == 'GetSlashCommands');
      expect(slashCall.$2['cascadeId'], cloudId);
      expect(slashCall.$2.containsKey('workspaceUris'), isFalse);
    },
  );

  testWidgets(
    'Cloud ConversationCapabilities blocks Fork, filters Orchestrator models, and hides unsupported mentions/slash commands',
    (tester) async {
      final backend = _CloudBackend();
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);

      await _pumpFuture(tester, ctrl.initialize());
      await _pumpFuture(tester, ctrl.refreshModels());

      // In local mode, Orchestrator model and local capabilities are enabled.
      expect(ctrl.activeCapabilities.fork, isTrue);
      expect(ctrl.activeCapabilities.orchestratorModels, isTrue);
      expect(ctrl.activeModels.any((m) => m.isOrchestrator), isTrue);

      ctrl.setExecutionMode('cloud');
      final cloudId = await _pumpFuture(tester, ctrl.createNewConversation());
      expect(cloudId, isNotNull);
      await _pumpFuture(tester, ctrl.selectConversation(cloudId!));

      final caps = ctrl.activeCapabilities;
      expect(caps.fork, isFalse);
      expect(caps.sideQuestion, isFalse);
      expect(caps.orchestratorModels, isFalse);
      expect(caps.voice, isFalse);
      expect(caps.browserSubagent, isFalse);
      expect(caps.localPaths, isFalse);
      expect(caps.conversationMentions, isFalse);
      expect(caps.pluginMentions, isFalse);

      // Orchestrator models are filtered out in Cloud.
      expect(ctrl.activeModels.any((m) => m.isOrchestrator), isFalse);
      expect(ctrl.activeModels, isNotEmpty);

      // ForkConversation in Cloud refuses cleanly without RPC.
      backend.rpcCalls.clear();
      await _pumpFuture(tester, ctrl.forkConversation(cloudId));
      expect(
        ctrl.lastError,
        'Forking is not supported in Cloud conversations.',
      );
      expect(
        backend.rpcCalls.where((c) => c.$1 == 'ForkConversation'),
        isEmpty,
      );

      // Slash commands in Cloud hide /btw and /browser.
      final slashes = allSlashCommands(ctrl);
      expect(slashes.containsKey('/btw'), isFalse);
      expect(slashes.containsKey('/browser'), isFalse);

      // Mentions in Cloud hide Chat and MCP categories.
      final mentions = matchingMentions(ctrl, '');
      expect(mentions.any((m) => m.category == 'Chat'), isFalse);
      expect(mentions.any((m) => m.category == 'MCP'), isFalse);
    },
  );

  testWidgets(
    'Cloud StartCascade barrier, VM warm-up/VmNotRunning recovery, 20 MB total limit, and chunked ReadFile',
    (tester) async {
      expect(kMaxTotalAttachmentBytes, 20 * 1024 * 1024);

      final backend = _CloudBackend()
        ..readFileChunksByUri['file:///home/antigravity/big.log'] = [
          'chunk-1-',
          'chunk-2-',
          'chunk-3',
        ]
        ..readFileErrorByUri['file:///home/antigravity/stopped.txt'] =
            'rpc error: VmNotRunning: sandbox is stopped';
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);

      await _pumpFuture(tester, ctrl.initialize());

      // 1. Switching to Cloud mode warms up a spare environment (cascadeId == '') and throttles repeats.
      backend.rpcCalls.clear();
      ctrl.setExecutionMode('cloud');
      await tester.pump(const Duration(milliseconds: 50));
      final spareWarmUps1 = backend.rpcCalls
          .where((c) => c.$1 == 'WarmUpEnvironment' && c.$2['cascadeId'] == '')
          .length;
      expect(spareWarmUps1, 1);

      await _pumpFuture(tester, ctrl.prepareSpareEnvironment());
      final spareWarmUps2 = backend.rpcCalls
          .where((c) => c.$1 == 'WarmUpEnvironment' && c.$2['cascadeId'] == '')
          .length;
      expect(spareWarmUps2, 1);

      // 2. StartCascade barrier delays StreamAgentStateUpdates and GetCascadeTrajectorySteps until settled.
      final cloudId = await _pumpFuture(tester, ctrl.createNewConversation());
      expect(cloudId, isNotNull);
      await _pumpFuture(tester, ctrl.selectConversation(cloudId!));

      final barrier = ctrl.beginStartCascadeBarrier(cloudId);
      backend.rpcCalls.clear();
      backend.streamCalls.clear();
      final selectFuture = ctrl.reloadActiveConversation();
      await tester.pump(const Duration(milliseconds: 50));
      expect(
        backend.streamCalls.where((s) => s.$2 == 'StreamAgentStateUpdates'),
        isEmpty,
      );
      expect(
        backend.rpcCalls.where((c) => c.$1 == 'GetCascadeTrajectorySteps'),
        isEmpty,
      );
      barrier.complete();
      await _pumpFuture(tester, selectFuture);
      expect(
        backend.streamCalls.where((s) => s.$2 == 'StreamAgentStateUpdates'),
        isNotEmpty,
      );
      expect(
        backend.rpcCalls.where((c) => c.$1 == 'GetCascadeTrajectorySteps'),
        isNotEmpty,
      );

      // 3. Chunked ReadFile follows truncated=true with offset until complete.
      backend.rpcCalls.clear();
      await _pumpFuture(
        tester,
        ctrl.openFile('file:///home/antigravity/big.log'),
      );
      expect(ctrl.openedFileContent, 'chunk-1-chunk-2-chunk-3');
      final readCalls = backend.rpcCalls
          .where((c) => c.$1 == 'ReadFile')
          .toList();
      expect(readCalls, hasLength(3));
      expect(readCalls[0].$2.containsKey('offset'), isFalse);
      expect(readCalls[1].$2['offset'], 8);
      expect(readCalls[2].$2['offset'], 16);

      // 4. VmNotRunning triggers forced WarmUpEnvironment and sets friendly error.
      backend.rpcCalls.clear();
      await _pumpFuture(
        tester,
        ctrl.openFile('file:///home/antigravity/stopped.txt'),
      );
      await tester.pump(const Duration(milliseconds: 50));
      expect(
        ctrl.lastError,
        contains(
          'Cloud environment is starting up. Please try again in a moment.',
        ),
      );
      final forcedWarmUps = backend.rpcCalls
          .where(
            (c) => c.$1 == 'WarmUpEnvironment' && c.$2['cascadeId'] == cloudId,
          )
          .toList();
      expect(forcedWarmUps, isNotEmpty);
    },
  );

  testWidgets(
    '.url.json artifacts stay outside collapsed work groups, strip suffix, show link icon, and resolve URL via ReadFile',
    (tester) async {
      // 1. Parsing + icon helpers.
      const artifactUri =
          'file:///home/antigravity/.brain/helium-yandex-fork.zip.url.json';
      expect(isUrlArtifactUri(artifactUri), isTrue);
      expect(
        stripUrlArtifactExtension('helium-yandex-fork.zip.url.json'),
        'helium-yandex-fork.zip',
      );
      expect(
        extractUrlArtifactTarget(
          '{"url": "https://storage.googleapis.com/downloads/helium-yandex-fork.zip"}',
        ),
        'https://storage.googleapis.com/downloads/helium-yandex-fork.zip',
      );
      expect(
        extractUrlArtifactTarget('javascript:alert(1)'),
        isNull,
      );

      final iconScheme = ColorScheme.fromSeed(
        seedColor: Colors.blue,
        brightness: Brightness.dark,
      );
      expect(
        AgyFileIcon.resolve(
          artifactUri,
          isDirectory: false,
          expanded: false,
          brightness: Brightness.dark,
          scheme: iconScheme,
        ).$1,
        Symbols.link_rounded,
      );

      // 2. ChatStep.fromJson strips .url.json, marks userFacing, and timeline_index keeps it outside workGroup.
      final step = ChatStep.fromJson(1, {
        'type': 'CORTEX_STEP_TYPE_CODE_ACTION',
        'status': 'CORTEX_STEP_STATUS_DONE',
        'codeAction': {
          'isArtifactFile': true,
          'actionSpec': {
            'targetFileUri': artifactUri,
            'createFile': {
              'replacementContent':
                  '{"url": "https://storage.googleapis.com/downloads/helium-yandex-fork.zip"}',
            },
          },
          'artifactMetadata': {
            'summary': 'Archive ready for download',
          },
        },
      });
      expect(step.isArtifact, isTrue);
      expect(step.isUrlArtifact, isTrue);
      expect(step.userFacing, isTrue);
      expect(step.text, 'helium-yandex-fork.zip');
      expect(
        step.artifactUrl,
        'https://storage.googleapis.com/downloads/helium-yandex-fork.zip',
      );

      final entries = buildChatTimelineEntries([
        ChatStep(
          index: 0,
          kind: ChatStepKind.runCommand,
          rawType: 'CORTEX_STEP_TYPE_RUN_COMMAND',
          status: 'CORTEX_STEP_STATUS_DONE',
          title: 'Run Command',
          text: 'zip -r helium-yandex-fork.zip .',
        ),
        step,
      ]);
      expect(entries, hasLength(2));
      expect(entries[0].workGroup, isNotNull);
      expect(entries[1].step, same(step));

      // 3. resolveUrlArtifact in Cloud calls ReadFile with conversationId and caches the URL.
      final backend = _CloudBackend()
        ..readFileBase64ByUri[artifactUri] = base64Encode(
          utf8.encode(
            '{"url": "https://storage.googleapis.com/downloads/helium-yandex-fork.zip"}',
          ),
        );
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);

      await _pumpFuture(tester, ctrl.initialize());
      ctrl.setExecutionMode('cloud');
      final cloudId = await _pumpFuture(tester, ctrl.createNewConversation());
      expect(cloudId, isNotNull);
      await _pumpFuture(tester, ctrl.selectConversation(cloudId!));

      backend.rpcCalls.clear();
      final resolved = await _pumpFuture(
        tester,
        ctrl.resolveUrlArtifact(artifactUri),
      );
      expect(
        resolved,
        'https://storage.googleapis.com/downloads/helium-yandex-fork.zip',
      );
      final readCall = backend.rpcCalls.firstWhere((c) => c.$1 == 'ReadFile');
      expect(readCall.$2['uri'], artifactUri);
      expect(readCall.$2['conversationId'], cloudId);

      // 4. ChatStepCard renders the link card with clean name (no .url.json) and link icon.
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAgyTheme(
            seedColor: Colors.blue,
            brightness: Brightness.dark,
          ),
          home: Scaffold(
            body: ChatStepCard(
              step: step,
              showThinking: false,
              codeFontSize: 13,
              controller: ctrl,
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('helium-yandex-fork.zip'), findsOneWidget);
      expect(find.text('helium-yandex-fork.zip.url.json'), findsNothing);
      expect(find.text('Archive ready for download'), findsOneWidget);
      expect(find.byIcon(Symbols.link_rounded), findsOneWidget);
    },
  );

  testWidgets(
    'artifactSnapshotsUpdate caches urlArtifactPayload URL so resolveUrlArtifact works even when VM is stopped',
    (tester) async {
      const artifactUri =
          'file:///home/antigravity/.brain/build-output.zip.url.json';
      final backend = _CloudBackend()
        ..readFileErrorByUri[artifactUri] = 'VmNotRunning: sandbox is stopped';
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);

      await _pumpFuture(tester, ctrl.initialize());
      ctrl.setExecutionMode('cloud');
      final cloudId = await _pumpFuture(tester, ctrl.createNewConversation());
      expect(cloudId, isNotNull);
      await _pumpFuture(tester, ctrl.selectConversation(cloudId!));

      backend.enqueueEvent(
        CoreEvent(
          type: 'streamMessage',
          raw: {
            'streamId': 'agent_state',
            'payload': {
              'update': {
                'conversationId': cloudId,
                'artifactSnapshotsUpdate': {
                  'artifactSnapshots': [
                    {
                      'artifactAbsoluteUri': artifactUri,
                      'artifactName': 'build-output.zip.url.json',
                      'urlArtifactPayload': {
                        'url': 'https://storage.googleapis.com/downloads/build-output.zip',
                        'title': 'build-output.zip',
                      },
                    },
                  ],
                },
              },
            },
          },
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));

      backend.rpcCalls.clear();
      final resolved = await _pumpFuture(
        tester,
        ctrl.resolveUrlArtifact(artifactUri),
      );
      expect(
        resolved,
        'https://storage.googleapis.com/downloads/build-output.zip',
      );
      // Resolved straight from artifactSnapshotsUpdate cache without calling ReadFile.
      expect(backend.rpcCalls.where((c) => c.$1 == 'ReadFile'), isEmpty);
    },
  );

  testWidgets(
    'downloadRemoteFile saves chunked Cloud binary to disk and binary card shows Download button',
    (tester) async {
      const binUri = 'file:///home/antigravity/archive.zip';
      final backend = _CloudBackend()
        ..readFileChunksByUri[binUri] = ['PK\x03\x04part1-', 'part2-end']
        ..readDirEntriesByUri['file:///home/antigravity'] = [
          {'uri': binUri, 'fileType': 'FILE_TYPE_FILE'},
        ];
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);

      await _pumpFuture(tester, ctrl.initialize());
      ctrl.setExecutionMode('cloud');
      final cloudId = await _pumpFuture(tester, ctrl.createNewConversation());
      expect(cloudId, isNotNull);
      await _pumpFuture(tester, ctrl.selectConversation(cloudId!));

      final bytesRes = await _pumpFuture(
        tester,
        ctrl.readRemoteFileBytes(binUri),
      );
      expect(bytesRes.ok, isTrue);
      expect(utf8.decode(bytesRes.bytes!), 'PK\x03\x04part1-part2-end');

      final tmpDir = Directory.systemTemp.createTempSync('repultion_dl_');
      addTearDown(() {
        if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
      });
      final outPath = '${tmpDir.path}/archive.zip';
      final res = await tester.runAsync(
        () => ctrl.downloadRemoteFile(binUri, outPath),
      );
      expect(res, isNotNull);
      expect(res!.ok, isTrue);
      expect(File(outPath).readAsStringSync(), 'PK\x03\x04part1-part2-end');

      await _pumpFuture(tester, ctrl.openFile(binUri));
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildAgyTheme(
            seedColor: Colors.blue,
            brightness: Brightness.dark,
          ),
          home: Scaffold(
            body: InspectorPanel(
              controller: ctrl,
              activeTab: InspectorTab.files,
              onTabChanged: (_) {},
              onClose: () {},
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('Download'), findsOneWidget);
    },
  );
}
