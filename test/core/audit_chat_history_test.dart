import 'dart:async';

import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/chat/history.dart';
import 'package:agy_client/core/chat/queue.dart';
import 'package:agy_client/core/chat/state.dart';
import 'package:agy_client/core/models.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _HistoryTestController extends HermeticTestController {
  _HistoryTestController({required super.backend, this.rpcHandler});

  final Future<Map<String, dynamic>> Function(
    String method,
    Map<String, dynamic> body,
    String service,
    Duration timeout,
  )?
  rpcHandler;

  final List<
    ({String method, Map<String, dynamic> body, String service, Duration timeout})
  >
  rpcCalls = [];

  ConversationState get state => conversationState;
  ConversationHistory get history => conversationHistory;
  MessageQueue get queue => messageQueue;

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    rpcCalls.add((
      method: method,
      body: Map<String, dynamic>.from(body),
      service: service,
      timeout: timeout,
    ));
    final handler = rpcHandler;
    if (handler != null) {
      return handler(method, body, service, timeout);
    }
    return super.rpc(method, body, service, timeout);
  }
}

Map<String, dynamic> _userStep(String text) => {
  'type': 'CORTEX_STEP_TYPE_USER_INPUT',
  'status': 'CORTEX_STEP_STATUS_DONE',
  'userInput': {
    'items': [
      {'text': text},
    ],
  },
};

Map<String, dynamic> _replyStep(String text) => {
  'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
  'status': 'CORTEX_STEP_STATUS_DONE',
  'plannerResponse': {'response': text},
};

void main() {
  test(
    'CH-2: search does not resurrect archived, btw and subagent conversations',
    () async {
      final backend = FakeNativeBackend(
        nativeLoaded: false,
        serverState: 'running',
        supportsEventWakeup: true,
        initialSettings: const ClientSettings(autoStartServer: false),
      );
      final ctrl = _HistoryTestController(
        backend: backend,
        rpcHandler: (method, body, service, timeout) async => switch (method) {
          'GetAllCascadeTrajectories' => {
            'trajectorySummaries': {
              'live': {
                'summary': 'Live Chat',
                'lastModifiedTime': '2026-12-01T12:00:00Z',
              },
              'arch': {
                'summary': 'Archived Chat',
                'annotations': {'archived': true},
                'lastModifiedTime': '2026-12-01T11:00:00Z',
              },
              'side': {
                'summary': 'Side Question',
                'trajectoryType': 'CORTEX_TRAJECTORY_TYPE_SIDE_QUESTION',
                'lastModifiedTime': '2026-12-01T10:00:00Z',
              },
              'sub': {
                'summary': 'Subagent',
                'trajectoryMetadata': {'parentConversationId': 'live'},
                'lastModifiedTime': '2026-12-01T09:00:00Z',
              },
            },
          },
          'SearchConversations' => {
            'results': [
              {'cascadeId': 'live', 'title': 'Live Chat'},
              {'cascadeId': 'arch', 'title': 'Archived Chat'},
              {'cascadeId': 'arch-stream', 'title': 'Archived From Stream'},
              {'cascadeId': 'side', 'title': 'Side Question'},
              {'cascadeId': 'sub', 'title': 'Subagent'},
            ],
          },
          'ListProjects' => const {'projectIds': []},
          _ => const {},
        },
      );
      try {
        await ctrl.initialize();
        ctrl.state.streamedSummaries['arch-stream'] = const ConversationSummary(
          cascadeId: 'arch-stream',
          trajectoryId: 'arch-stream',
          title: 'Archived From Stream',
          archived: true,
        );
        await ctrl.refreshConversations();
        expect(ctrl.conversations.map((c) => c.cascadeId).toList(), ['live']);
      } finally {
        ctrl.dispose();
      }
    },
  );

  test(
    'CH-8: stream delete during refresh is not overwritten',
    () async {
      final getAllGate = Completer<Map<String, dynamic>>();
      final cloudProjectsGate = Completer<Map<String, dynamic>>();
      var holdGetAll = false;
      var getAllCount = 0;

      final backend = FakeNativeBackend(
        nativeLoaded: false,
        serverState: 'running',
        supportsEventWakeup: true,
        initialSettings: const ClientSettings(autoStartServer: false),
      );
      final ctrl = _HistoryTestController(
        backend: backend,
        rpcHandler: (method, body, service, timeout) async {
          if (method == 'GetAllCascadeTrajectories') {
            if (holdGetAll) {
              getAllCount++;
              return getAllGate.future;
            }
            return {
              'trajectorySummaries': {
                'live': {
                  'summary': 'Newer GetAll Title',
                  'stepCount': 5,
                  'lastModifiedTime': '2026-12-02T12:00:00Z',
                },
              },
            };
          }
          if (method == 'SearchConversations') {
            return {
              'results': [
                {'cascadeId': 'gone', 'title': 'Gone Chat'},
                {'cascadeId': 'live', 'title': 'Old Title', 'workspaceName': 'repo'},
                {'cascadeId': 'older', 'title': 'Older Chat'},
              ],
            };
          }
          if (method == 'ListProjects') {
            if (holdGetAll && body['backend'] == 'BACKEND_TYPE_REMOTE_AICODE') {
              return cloudProjectsGate.future;
            }
            return const {'projectIds': ['proj-1']};
          }
          if (method == 'ReadProjects') {
            return {
              'projects': [
                {
                  'id': 'proj-1',
                  'name': 'Repo',
                  'projectConversations': {
                    'conversations': [
                      {'conversationId': 'gone'},
                      {'conversationId': 'live'},
                      {'conversationId': 'older'},
                    ],
                  },
                  'updatedAt': '2026-12-01T12:00:00Z',
                },
              ],
            };
          }
          return const {};
        },
      );
      try {
        await ctrl.initialize();
        await Future<void>.delayed(const Duration(milliseconds: 20));
        ctrl.rpcCalls.clear();
        holdGetAll = true;
        final refresh = ctrl.refreshConversations();
        await pumpUntil(() => getAllCount == 1);

        // Delete arrives even before GetAll returns.
        backend.enqueueEvent(
          const CoreEvent(
            type: 'streamMessage',
            raw: {
              'streamId': 'summaries_local',
              'payload': {
                'deletes': ['gone-early'],
              },
            },
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));

        getAllGate.complete({
          'trajectorySummaries': {
            'gone-early': {
              'trajectoryId': 'traj-gone-early',
              'summary': 'Early Gone',
              'lastModifiedTime': '2026-12-01T15:00:00Z',
            },
            'gone': {
              'trajectoryId': 'traj-gone',
              'summary': 'Gone Chat',
              'lastModifiedTime': '2026-12-01T14:00:00Z',
            },
            'live': {
              'summary': 'Old Title',
              'stepCount': 2,
              'lastModifiedTime': '2026-12-01T10:00:00Z',
            },
            'older': {
              'summary': 'Older Chat',
              'lastModifiedTime': '2026-12-01T13:00:00Z',
            },
          },
        });
        await pumpUntil(
          () => ctrl.rpcCalls.any(
            (c) =>
                c.method == 'ListProjects' &&
                c.body['backend'] == 'BACKEND_TYPE_REMOTE_AICODE',
          ),
        );

        // While cloud ListProjects is blocked: delete 'gone', rename 'live', flip order.
        backend.enqueueEvent(
          const CoreEvent(
            type: 'streamMessage',
            raw: {
              'streamId': 'summaries_local',
              'payload': {
                'deletes': ['gone'],
                'updates': {
                  'live': {
                    'summary': 'Renamed In Stream',
                    'lastModifiedTime': '2026-12-01T16:00:00Z',
                  },
                },
              },
            },
          ),
        );
        await pumpUntil(
          () => ctrl.state.streamedSummaries['live']?.title == 'Renamed In Stream',
        );

        cloudProjectsGate.complete(const {'projectIds': []});
        await refresh;

        expect(
          ctrl.conversations.map((c) => c.cascadeId).toList(),
          ['live', 'older'],
        );
        expect(ctrl.conversations.first.title, 'Renamed In Stream');
        expect(ctrl.conversations.first.workspaceName, 'repo');
        expect(ctrl.state.trajectoryIdsByCascadeId.containsKey('gone-early'), isFalse);
        expect(ctrl.state.trajectoryIdsByCascadeId.containsKey('gone'), isFalse);
        expect(
          ctrl.state.projects.single.conversationIds,
          ['live', 'older'],
        );

        // Second refresh with no stream update must keep newer GetAll values over stale streamedSummaries.
        holdGetAll = false;
        await ctrl.refreshConversations();
        final live = ctrl.conversations.singleWhere((c) => c.cascadeId == 'live');
        expect(live.title, 'Newer GetAll Title');
        expect(live.stepCount, 5);
      } finally {
        ctrl.dispose();
      }
    },
  );

  test(
    'CH-9: first message of a new conversation does not wait for full refresh',
    () async {
      final cloudProjectsGate = Completer<Map<String, dynamic>>();
      var cloudProjectsCalled = false;
      var sendCalled = false;
      final backend = FakeNativeBackend(
        nativeLoaded: false,
        serverState: 'running',
        supportsEventWakeup: true,
        initialSettings: const ClientSettings(autoStartServer: false),
      );
      final ctrl = _HistoryTestController(
        backend: backend,
        rpcHandler: (method, body, service, timeout) async {
          switch (method) {
            case 'StartCascade':
              return {'cascadeId': 'new-1', 'trajectoryId': 'traj-new-1'};
            case 'SendUserCascadeMessage':
              sendCalled = true;
              return const {};
            case 'GetCascadeTrajectorySteps':
              return const {'steps': []};
            case 'GetAllCascadeTrajectories':
              return const {'trajectorySummaries': {}};
            case 'SearchConversations':
              return const {'results': []};
            case 'ListProjects':
              if (body['backend'] == 'BACKEND_TYPE_REMOTE_AICODE') {
                cloudProjectsCalled = true;
                return cloudProjectsGate.future;
              }
              return const {'projectIds': []};
            default:
              return const {};
          }
        },
      );
      try {
        await ctrl.initialize();
        final sending = ctrl.sendMessage('hello new');
        await pumpUntil(() => sendCalled, budget: const Duration(seconds: 2));

        expect(cloudProjectsGate.isCompleted, isFalse);
        expect(ctrl.activeCascadeId, 'new-1');
        expect(ctrl.conversations.map((c) => c.cascadeId), contains('new-1'));

        cloudProjectsGate.complete(const {'projectIds': []});
        await sending;
        expect(cloudProjectsCalled, isTrue);
      } finally {
        if (!cloudProjectsGate.isCompleted) {
          cloudProjectsGate.complete(const {'projectIds': []});
        }
        ctrl.dispose();
      }
    },
  );

  test(
    'CH-14: reconcile does not depend on a status field missing from steps response',
    () async {
      var failSend = true;
      Map<String, dynamic> trajResponse = const {};
      final backend = FakeNativeBackend(
        nativeLoaded: false,
        serverState: 'running',
        supportsEventWakeup: true,
        initialSettings: const ClientSettings(autoStartServer: false),
      );
      final ctrl = _HistoryTestController(
        backend: backend,
        rpcHandler: (method, body, service, timeout) async {
          if (method == 'SendUserCascadeMessage' && failSend) {
            failSend = false;
            throw TimeoutException('Send timed out');
          }
          if (method == 'GetCascadeTrajectorySteps') {
            return const {'steps': []};
          }
          if (method == 'GetCascadeTrajectory') {
            return trajResponse;
          }
          return const {};
        },
      );
      try {
        await ctrl.initialize();
        await ctrl.selectConversation('c');

        // Start send while queue is ready, then simulate server being active
        // (steps response omits status) when retrying after timeout.
        await ctrl.sendMessage('maybe landed');
        expect(ctrl.queuedMessages, hasLength(1));
        expect(
          ctrl.rpcCalls.where((c) => c.method == 'SendUserCascadeMessage'),
          hasLength(1),
        );

        // Sub-case A: live state says RUNNING, steps response omits status.
        ctrl.state.conversationRunStates['c'] = (
          status: 'CASCADE_RUN_STATUS_RUNNING',
          idle: false,
        );
        ctrl.retryQueuedMessage(ctrl.queuedMessages.single);
        await pumpUntil(
          () => !ctrl.queuedMessages.single.sending &&
              (ctrl.queuedMessages.single.error?.contains('still active') ?? false),
        );
        expect(
          ctrl.rpcCalls.where((c) => c.method == 'SendUserCascadeMessage'),
          hasLength(1),
        );

        // Sub-case B: no runState, summary says notFullyIdle.
        ctrl.state.conversationRunStates.remove('c');
        ctrl.state.streamedSummaries['c'] = const ConversationSummary(
          cascadeId: 'c',
          trajectoryId: 'c',
          title: 'Active',
          notFullyIdle: true,
        );
        ctrl.retryQueuedMessage(ctrl.queuedMessages.single);
        await pumpUntil(
          () => !ctrl.queuedMessages.single.sending &&
              (ctrl.queuedMessages.single.error?.contains('still active') ?? false),
        );
        expect(
          ctrl.rpcCalls.where((c) => c.method == 'SendUserCascadeMessage'),
          hasLength(1),
        );

        // Sub-case C: no runState or summary, GetCascadeTrajectory says RUNNING.
        ctrl.state.streamedSummaries.remove('c');
        trajResponse = const {'status': 'CASCADE_RUN_STATUS_RUNNING'};
        ctrl.retryQueuedMessage(ctrl.queuedMessages.single);
        await pumpUntil(
          () => !ctrl.queuedMessages.single.sending &&
              (ctrl.queuedMessages.single.error?.contains('still active') ?? false),
        );
        expect(
          ctrl.rpcCalls.where((c) => c.method == 'SendUserCascadeMessage'),
          hasLength(1),
        );

        // Sub-case D: completely unknown status must be treated as ambiguous (no duplicate resend).
        trajResponse = const {};
        ctrl.retryQueuedMessage(ctrl.queuedMessages.single);
        await pumpUntil(
          () => !ctrl.queuedMessages.single.sending &&
              (ctrl.queuedMessages.single.error?.contains('Could not verify') ?? false),
        );
        expect(
          ctrl.rpcCalls.where((c) => c.method == 'SendUserCascadeMessage'),
          hasLength(1),
        );

        // Sub-case E: GetCascadeTrajectory confirms IDLE -> safe to resend.
        trajResponse = const {'status': 'CASCADE_RUN_STATUS_IDLE'};
        ctrl.retryQueuedMessage(ctrl.queuedMessages.single);
        await pumpUntil(
          () =>
              ctrl.rpcCalls
                  .where((c) => c.method == 'SendUserCascadeMessage')
                  .length ==
              2,
        );
        expect(ctrl.queuedMessages, isEmpty);
      } finally {
        ctrl.dispose();
      }
    },
  );

  test(
    'CH-16: revert resets baseline step count',
    () async {
      var steps = <Map<String, dynamic>>[
        _userStep('u0'),
        _replyStep('r0'),
        _userStep('u1'),
        _replyStep('r1'),
        _userStep('u2'),
        _replyStep('r2'),
      ];
      var failSend = true;
      final backend = FakeNativeBackend(
        nativeLoaded: false,
        serverState: 'running',
        supportsEventWakeup: true,
        initialSettings: const ClientSettings(autoStartServer: false),
      );
      final ctrl = _HistoryTestController(
        backend: backend,
        rpcHandler: (method, body, service, timeout) async {
          if (method == 'GetCascadeTrajectorySteps') {
            return {'steps': steps};
          }
          if (method == 'RevertToCascadeStep') {
            steps = [_userStep('u0'), _replyStep('r0')];
            return const {};
          }
          if (method == 'SendUserCascadeMessage' && failSend) {
            failSend = false;
            // Server actually persisted the edited message at index 2 (< old stepCount 6).
            steps = [...steps, _userStep('edited')];
            throw TimeoutException('Send timed out');
          }
          return const {};
        },
      );
      try {
        await ctrl.initialize();
        ctrl.state.streamedSummaries['c'] = const ConversationSummary(
          cascadeId: 'c',
          trajectoryId: 'c',
          title: 'Chat',
          stepCount: 6,
        );
        await ctrl.selectConversation('c');
        expect(ctrl.activeSteps, hasLength(6));

        final reverted = await ctrl.revertToStep(2, conversationOnly: true);
        expect(reverted, isTrue);
        expect(ctrl.activeSteps, hasLength(2));
        expect(ctrl.state.summaryFor('c')?.stepCount, 2);
        expect(ctrl.queue.knownSteps['c']?.stepCount, 2);

        // Even if summary still carries a stale higher stepCount, active loaded steps win.
        ctrl.state.streamedSummaries['c'] = const ConversationSummary(
          cascadeId: 'c',
          trajectoryId: 'c',
          title: 'Chat',
          stepCount: 10,
        );
        await ctrl.sendMessage('edited');
        await pumpUntil(() => ctrl.queuedMessages.isEmpty);
        expect(
          ctrl.rpcCalls.where((c) => c.method == 'SendUserCascadeMessage'),
          hasLength(1),
        );
      } finally {
        ctrl.dispose();
      }
    },
  );

  test(
    'CH-17: shorter trajectory removes trailing steps',
    () async {
      var steps = <Map<String, dynamic>>[
        _userStep('u0'),
        _replyStep('r0'),
        _userStep('u1'),
        _replyStep('r1'),
      ];
      Completer<Map<String, dynamic>>? heldSync;
      final backend = FakeNativeBackend(
        nativeLoaded: false,
        serverState: 'running',
        supportsEventWakeup: true,
        initialSettings: const ClientSettings(autoStartServer: false),
      );
      final ctrl = _HistoryTestController(
        backend: backend,
        rpcHandler: (method, body, service, timeout) async {
          if (method == 'GetCascadeTrajectorySteps') {
            if (heldSync != null) {
              final completer = heldSync!;
              heldSync = null;
              return completer.future;
            }
            return {'steps': steps};
          }
          return const {};
        },
      );
      try {
        await ctrl.initialize();
        await ctrl.selectConversation('c');
        await ctrl.openSplitConversation('c');
        expect(ctrl.activeSteps.map((s) => s.text), ['u0', 'r0', 'u1', 'r1']);
        expect(ctrl.splitSteps.map((s) => s.text), ['u0', 'r0', 'u1', 'r1']);

        // Shorten server trajectory and force sync via interaction timeout helper path or reconnect.
        steps = [_userStep('u0'), _replyStep('r0')];
        backend.enqueueEvent(
          const CoreEvent(
            type: 'streamClosed',
            raw: {'streamId': 'agent_state', 'error': 'EOF'},
          ),
        );
        backend.enqueueEvent(
          const CoreEvent(
            type: 'streamClosed',
            raw: {'streamId': 'agent_state_split', 'error': 'EOF'},
          ),
        );
        await pumpUntil(
          () => ctrl.activeSteps.length == 2 && ctrl.splitSteps.length == 2,
          budget: const Duration(seconds: 5),
        );
        expect(ctrl.activeSteps.map((s) => s.text), ['u0', 'r0']);
        expect(ctrl.splitSteps.map((s) => s.text), ['u0', 'r0']);
        expect(ctrl.queue.knownSteps['c']?.stepCount, 2);

        // Reset retry backoff via a benign update before the second reconnect check.
        backend.enqueueEvent(
          const CoreEvent(
            type: 'streamMessage',
            raw: {
              'streamId': 'agent_state',
              'payload': {
                'update': {'conversationId': 'c'},
              },
            },
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));

        // Race check: live step arriving while sync RPC is in flight must not be deleted.
        heldSync = Completer<Map<String, dynamic>>();
        backend.enqueueEvent(
          const CoreEvent(
            type: 'streamClosed',
            raw: {'streamId': 'agent_state', 'error': 'EOF'},
          ),
        );
        final syncGate = heldSync!;
        await pumpUntil(
          () =>
              ctrl.rpcCalls
                  .where((c) => c.method == 'GetCascadeTrajectorySteps')
                  .length >=
              5,
          budget: const Duration(seconds: 5),
        );
        backend.enqueueEvent(
          CoreEvent(
            type: 'streamMessage',
            raw: {
              'streamId': 'agent_state',
              'payload': {
                'update': {
                  'conversationId': 'c',
                  'mainTrajectoryUpdate': {
                    'stepsUpdate': {
                      'indices': [2],
                      'steps': [_replyStep('live step 2')],
                    },
                  },
                },
              },
            },
          ),
        );
        await pumpUntil(() => ctrl.activeSteps.length == 3);
        syncGate.complete({'steps': [_userStep('u0'), _replyStep('r0')]});
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(ctrl.activeSteps.map((s) => s.text), ['u0', 'r0', 'live step 2']);
      } finally {
        ctrl.dispose();
      }
    },
  );

  test(
    'CH-18: history load failure sets lastError',
    () async {
      final heldMain = Completer<Map<String, dynamic>>();
      final heldSplit = Completer<Map<String, dynamic>>();
      final backend = FakeNativeBackend(
        nativeLoaded: false,
        serverState: 'running',
        supportsEventWakeup: true,
        initialSettings: const ClientSettings(autoStartServer: false),
      );
      final ctrl = _HistoryTestController(
        backend: backend,
        rpcHandler: (method, body, service, timeout) async {
          if (method == 'GetCascadeTrajectorySteps') {
            final id = body['cascadeId'];
            if (id == 'fail-main') throw StateError('history boom');
            if (id == 'fail-split') throw StateError('split boom');
            if (id == 'stale-main') return heldMain.future;
            if (id == 'stale-split') return heldSplit.future;
            return {'steps': [_replyStep('ok')]};
          }
          return const {};
        },
      );
      try {
        await ctrl.initialize();

        await ctrl.selectConversation('fail-main');
        expect(ctrl.lastError, contains('history boom'));
        expect(ctrl.state.loadingConversation, isFalse);

        // Stale failure must not overwrite lastError after switching away.
        ctrl.clearError();
        final staleMain = ctrl.selectConversation('stale-main');
        await ctrl.selectConversation('ok-main');
        heldMain.completeError(StateError('stale main boom'));
        await staleMain;
        expect(ctrl.lastError, isNull);

        await ctrl.openSplitConversation('fail-split');
        expect(ctrl.lastError, contains('split boom'));

        ctrl.clearError();
        final staleSplit = ctrl.openSplitConversation('stale-split');
        await ctrl.openSplitConversation('ok-split');
        heldSplit.completeError(StateError('stale split boom'));
        await staleSplit;
        expect(ctrl.lastError, isNull);
      } finally {
        ctrl.dispose();
      }
    },
  );

  test(
    'CH-19: agent_state update without conversationId is ignored',
    () async {
      final backend = FakeNativeBackend(
        nativeLoaded: false,
        serverState: 'running',
        supportsEventWakeup: true,
        initialSettings: const ClientSettings(autoStartServer: false),
      );
      final ctrl = _HistoryTestController(
        backend: backend,
        rpcHandler: (method, body, service, timeout) async => switch (method) {
          'GetCascadeTrajectorySteps' => {'steps': [_userStep('initial')]},
          _ => const {},
        },
      );
      try {
        await ctrl.initialize();
        await ctrl.selectConversation('c');
        await ctrl.openSplitConversation('c');
        expect(ctrl.activeSteps.map((s) => s.text), ['initial']);
        expect(ctrl.splitSteps.map((s) => s.text), ['initial']);

        for (final streamId in ['agent_state', 'agent_state_split']) {
          for (final badId in [null, '']) {
            backend.enqueueEvent(
              CoreEvent(
                type: 'streamMessage',
                raw: {
                  'streamId': streamId,
                  'payload': {
                    'update': {
                      'conversationId': ?badId,
                      'status': 'CASCADE_RUN_STATUS_RUNNING',
                      'mainTrajectoryUpdate': {
                        'stepsUpdate': {
                          'indices': [1],
                          'steps': [_replyStep('leaked from another chat')],
                        },
                      },
                    },
                  },
                },
              ),
            );
          }
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(ctrl.activeSteps.map((s) => s.text), ['initial']);
        expect(ctrl.splitSteps.map((s) => s.text), ['initial']);
        expect(ctrl.activeRunStatus, isEmpty);
      } finally {
        ctrl.dispose();
      }
    },
  );

  test(
    'X-4 + CH-24: unresolved trajectory id is cached per cascade until context changes',
    () async {
      final backend = FakeNativeBackend(
        nativeLoaded: false,
        serverState: 'running',
        supportsEventWakeup: true,
        initialSettings: const ClientSettings(autoStartServer: false),
      );
      final ctrl = _HistoryTestController(
        backend: backend,
        rpcHandler: (method, body, service, timeout) async => switch (method) {
          'GetCascadeTrajectorySteps' => const {'steps': []},
          'GetCascadeTrajectory' => const {},
          'GetAllCascadeTrajectories' => const {'trajectorySummaries': {}},
          'HandleCascadeUserInteraction' => const {},
          _ => const {},
        },
      );
      try {
        await ctrl.initialize();
        await ctrl.selectConversation('x');
        await Future<void>.delayed(const Duration(milliseconds: 20));
        ctrl.rpcCalls.clear();

        await ctrl.respondToInteraction(
          cascadeId: 'x',
          stepIndex: 1,
          interactionPayload: {
            'runCommand': {'confirm': true},
          },
        );
        final trajCalls1 = ctrl.rpcCalls
            .where((c) => c.method == 'GetCascadeTrajectory')
            .toList();
        final allCalls1 = ctrl.rpcCalls
            .where((c) => c.method == 'GetAllCascadeTrajectories')
            .toList();
        expect(trajCalls1, hasLength(1));
        expect(allCalls1, hasLength(1));
        expect(trajCalls1.single.timeout, const Duration(seconds: 5));
        expect(allCalls1.single.timeout, const Duration(seconds: 5));
        expect(allCalls1.single.body['excludeSubtrajectories'], isTrue);

        // Second click must reuse negative cache (no extra resolving RPCs).
        await ctrl.respondToInteraction(
          cascadeId: 'x',
          stepIndex: 2,
          interactionPayload: {
            'runCommand': {'confirm': true},
          },
        );
        expect(
          ctrl.rpcCalls.where((c) => c.method == 'GetCascadeTrajectory'),
          hasLength(1),
        );
        expect(
          ctrl.rpcCalls.where((c) => c.method == 'GetAllCascadeTrajectories'),
          hasLength(1),
        );

        // Changing serverContext (via server restart) invalidates the negative cache.
        final prevContext = ctrl.serverContext;
        ctrl.stopServer();
        ctrl.startServer();
        expect(ctrl.serverContext, isNot(prevContext));
        await Future<void>.delayed(const Duration(milliseconds: 20));
        final allBefore = ctrl.rpcCalls
            .where((c) => c.method == 'GetAllCascadeTrajectories')
            .length;
        final trajBefore = ctrl.rpcCalls
            .where((c) => c.method == 'GetCascadeTrajectory')
            .length;
        await ctrl.respondToInteraction(
          cascadeId: 'x',
          stepIndex: 3,
          interactionPayload: {
            'runCommand': {'confirm': true},
          },
        );
        expect(
          ctrl.rpcCalls.where((c) => c.method == 'GetCascadeTrajectory'),
          hasLength(trajBefore + 1),
        );
        expect(
          ctrl.rpcCalls.where((c) => c.method == 'GetAllCascadeTrajectories'),
          hasLength(allBefore + 1),
        );
      } finally {
        ctrl.dispose();
      }
    },
  );
}
