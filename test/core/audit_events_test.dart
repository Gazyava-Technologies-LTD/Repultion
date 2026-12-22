import 'dart:async';

import 'package:agy_client/core/models.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _Controller extends HermeticTestController {
  _Controller(_RpcFakeBackend backend) : super(backend: backend);

  @override
  Future<void> checkBackendUpdates({bool silent = false}) async {}

  @override
  Future<void> loadGeminiUserSettings() async {}

  @override
  Future<void> refreshWslDistros() async {}
}

class _RpcFakeBackend extends FakeNativeBackend {
  _RpcFakeBackend({super.serverState})
    : super(nativeLoaded: false, supportsEventWakeup: true);

  final rpcMethods = <String>[];
  final caught = <String>[];
  Completer<String>? _heldRpc;

  Future<String> holdNextRpc() => (_heldRpc = Completer<String>()).future;

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    rpcMethods.add(method);
    final held = _heldRpc;
    if (held != null) {
      _heldRpc = null;
      held.complete(requestId);
    } else {
      enqueueEvent(_rpcSuccess(requestId, const {}));
    }
  }

  @override
  void logDiag(String level, String tag, String message) {
    if (tag == 'APPLY_EVENT' || tag == 'POLL_EVENTS') caught.add(tag);
  }
}

CoreEvent _rpcSuccess(String requestId, Map<String, dynamic> data) => CoreEvent(
  type: 'rpcResult',
  raw: {'type': 'rpcResult', 'requestId': requestId, 'ok': true, 'data': data},
);

CoreEvent _streamMessage(String streamId, Map<String, dynamic> payload) =>
    CoreEvent(
      type: 'streamMessage',
      raw: {'streamId': streamId, 'payload': payload},
    );

void main() {
  testWidgets('malformed event does not drop the rest of the batch', (
    tester,
  ) async {
    final backend = _RpcFakeBackend(serverState: 'running');
    final ctrl = _Controller(backend);
    try {
      await ctrl.initialize();
      await tester.pump();

      var statusNotifications = 0;
      ctrl.serverChanges.addListener(() => statusNotifications++);
      final heldRpc = backend.holdNextRpc();
      var refreshed = false;
      final pending = ctrl.refreshConversations().then((_) => refreshed = true);
      final requestId = await heldRpc;
      expect(backend.rpcMethods.last, 'GetAllCascadeTrajectories');
      backend.enqueueEvents([
        // Accumulate a change before the event that throws.
        const CoreEvent(
          type: 'serverStatus',
          raw: {
            'status': {'state': 'running', 'port': 7671, 'pid': 4242},
          },
        ),
        const CoreEvent(
          type: 'serverStatus',
          raw: {'type': 'serverStatus', 'status': 'garbage'},
        ),
        _rpcSuccess(requestId, const {'trajectorySummaries': {}}),
      ]);
      await tester.pump();

      expect(
        (refreshed: refreshed, statusNotifications: statusNotifications),
        (refreshed: true, statusNotifications: 1),
      );
      await pending;
      expect(ctrl.lastError, isNull);
      expect(backend.caught, ['APPLY_EVENT']);
    } finally {
      ctrl.dispose();
    }
  });

  testWidgets('malformed stream message does not drop streamClosed', (
    tester,
  ) async {
    final backend = _RpcFakeBackend();
    final ctrl = _Controller(backend);
    try {
      await ctrl.initialize();
      final closed = <String?>[];
      final received = <int>[];
      ctrl.startPoolStream(
        'test_stream',
        '',
        'test_service',
        'test_method',
        const {},
        (payload) =>
            received.addAll(List<int>.from(payload['indices'] as List)),
        onClose: closed.add,
      );
      backend.enqueueEvents([
        _streamMessage('test_stream', const {
          'indices': [1],
        }),
        _streamMessage('test_stream', const {
          'indices': ['x'],
        }),
        const CoreEvent(type: 'streamClosed', raw: {'streamId': 'test_stream'}),
      ]);
      await tester.pump();

      expect(received, [1]);
      expect(closed, [null]);
      expect(backend.caught, ['APPLY_EVENT']);
    } finally {
      ctrl.dispose();
    }
  });

  for (final streamId in ['agent_state', 'agent_state_split']) {
    testWidgets('$streamId keeps valid steps in a malformed update', (
      tester,
    ) async {
      final backend = _RpcFakeBackend(serverState: 'running');
      final ctrl = _Controller(backend);
      try {
        await ctrl.initialize();
        await tester.pump();
        final split = streamId == 'agent_state_split';
        final selection = split
            ? ctrl.openSplitConversation('chat')
            : ctrl.selectConversation('chat');
        await tester.pump();
        await selection;
        backend.enqueueEvents([
          _streamMessage(streamId, const {'update': 'bad'}),
          _streamMessage(streamId, const {
            'update': {'mainTrajectoryUpdate': 'bad'},
          }),
          _streamMessage(streamId, const {
            'update': {
              'mainTrajectoryUpdate': {'stepsUpdate': 'bad'},
            },
          }),
          _streamMessage(streamId, const {
            'update': {
              'conversationId': 'chat',
              'mainTrajectoryUpdate': {
                'stepsUpdate': {
                  'indices': ['x', 17, 18, 19, 20],
                  'steps': [
                    {
                      'plannerResponse': {'response': 'discard this step'},
                    },
                    {
                      'userInput': {'items': false, 'query': 'user fallback'},
                    },
                    {
                      'plannerResponse': {
                        'modifiedResponse': 3,
                        'response': 'assistant fallback',
                      },
                    },
                    {
                      'notifyUser': {
                        'reviewAbsoluteUris': false,
                        'notificationContent': 'update',
                      },
                    },
                    {
                      'listDirectory': {
                        'results': false,
                        'children': ['child'],
                      },
                    },
                    {
                      'plannerResponse': {'response': 'positional index'},
                    },
                  ],
                },
              },
            },
          }),
        ]);
        await tester.pump();

        final steps = split ? ctrl.splitSteps : ctrl.activeSteps;
        expect(
          {for (final step in steps) step.index: step.text},
          {
            17: 'user fallback',
            18: 'assistant fallback',
            19: 'update',
            20: '',
            5: 'positional index',
          },
        );
        expect(
          steps.singleWhere((step) => step.index == 20).subtitle,
          '1 items',
        );
        expect(backend.caught, isEmpty);
      } finally {
        ctrl.dispose();
      }
    });
  }
}
