import 'dart:async';

import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/widgets/composer_popovers.dart';
import 'package:flutter_test/flutter_test.dart';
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
  final Map<String, List<Map<String, dynamic>>> stepsById = {};
  int _cascadeSeq = 0;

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
        respond(
          ok: true,
          data: {'steps': stepsById[body['cascadeId']] ?? const []},
        );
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
}
