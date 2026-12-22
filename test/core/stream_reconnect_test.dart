import 'package:agy_client/core/models.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _Streams extends FakeNativeBackend {
  _Streams() : super(nativeLoaded: false, serverState: 'running');

  final events = <CoreEvent>[];
  final starts = <String>[];
  bool handleRpc = false;
  final Map<String, List<Map<String, dynamic>>> stepsById = {};

  @override
  void startStream(String streamId, String service, String method, Map<String, dynamic> body) {
    starts.add(body['conversationId'] as String? ?? streamId);
  }

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    if (!handleRpc) {
      super.rpcAsync(requestId, service, method, body);
      return;
    }
    events.add(
      CoreEvent(
        type: 'rpcResult',
        raw: {
          'requestId': requestId,
          'ok': true,
          'data': switch (method) {
            'GetCascadeTrajectorySteps' => <String, dynamic>{
              'steps': stepsById[body['cascadeId']] ?? const [],
            },
            _ => <String, dynamic>{},
          },
        },
      ),
    );
  }

  void close(String id) {
    events.add(CoreEvent(type: 'streamClosed', raw: {'streamId': id, 'error': 'EOF'}));
  }

  @override
  List<CoreEvent> pollEvents() {
    final results = [...super.pollEvents(), ...events];
    events.clear();
    return results;
  }
}

void main() {
  testWidgets('a closed split stream reconnects once and never revives a stale selection', (
    tester,
  ) async {
    final backend = _Streams();
    final ctrl = createHermeticController(backend: backend);
    try {
      await ctrl.initialize();
      Future<void> advance(int seconds) async {
        for (var i = 0; i < seconds * 4; i++) {
          await tester.pump(const Duration(milliseconds: 250));
        }
      }

      final first = ctrl.openSplitConversation('first');
      await advance(2);
      await first;
      for (var i = 0; i < 650; i++) {
        backend.close('agent_state_split');
      }
      await advance(3);
      expect(ctrl.logs, hasLength(600));
      expect(backend.starts.where((id) => id == 'first'), hasLength(2));
      backend.close('agent_state_split');
      await advance(1);
      final next = ctrl.openSplitConversation('second');
      await advance(4);
      await next;
      expect(backend.starts.where((id) => id == 'first'), hasLength(2));
      expect(backend.starts.where((id) => id == 'second'), hasLength(1));
      backend.close('agent_state_split');
      await advance(1);
      ctrl.stopServer();
      await advance(3);
      expect(backend.starts.where((id) => id == 'second'), hasLength(1));

      ctrl.startServer();
      await advance(5);
      expect(backend.starts.where((id) => id == 'first'), hasLength(2));
      expect(backend.starts.where((id) => id == 'second'), hasLength(2));

      final main = ctrl.selectConversation('main');
      await advance(3);
      await main;
      ctrl.stopServer();
      ctrl.startServer();
      await advance(5);
      expect(backend.starts.where((id) => id == 'main'), hasLength(2));
      expect(backend.starts.where((id) => id == 'second'), hasLength(3));
    } finally {
      ctrl.dispose();
    }
  });

  testWidgets(
    'split reconnect and server restart hydrate splitSteps via _syncSplitTrajectory',
    (tester) async {
      Map<String, dynamic> user(String text) => {
        'type': 'CORTEX_STEP_TYPE_USER_INPUT',
        'status': 'CORTEX_STEP_STATUS_DONE',
        'userInput': {
          'items': [
            {'text': text},
          ],
        },
      };
      Map<String, dynamic> reply(String text) => {
        'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
        'status': 'CORTEX_STEP_STATUS_DONE',
        'plannerResponse': {'response': text},
      };

      final backend = _Streams()..handleRpc = true;
      backend.stepsById['split'] = [user('q1'), reply('a1')];
      final ctrl = createHermeticController(backend: backend);
      try {
        await ctrl.initialize();
        Future<void> advance(int seconds) async {
          for (var i = 0; i < seconds * 4; i++) {
            await tester.pump(const Duration(milliseconds: 250));
          }
        }

        final opening = ctrl.openSplitConversation('split');
        await advance(2);
        await opening;
        expect(ctrl.splitSteps.map((s) => s.text), ['q1', 'a1']);

        backend.stepsById['split'] = [
          user('q1'),
          reply('a1'),
          user('q2'),
          reply('a2'),
        ];
        backend.close('agent_state_split');
        await advance(3);
        expect(ctrl.splitSteps.map((s) => s.text), ['q1', 'a1', 'q2', 'a2']);

        ctrl.stopServer();
        await advance(1);
        backend.stepsById['split'] = [
          user('q1'),
          reply('a1'),
          user('q2'),
          reply('a2'),
          reply('after restart'),
        ];
        ctrl.startServer();
        await advance(4);
        expect(
          ctrl.splitSteps.map((s) => s.text),
          ['q1', 'a1', 'q2', 'a2', 'after restart'],
        );
      } finally {
        ctrl.dispose();
      }
    },
  );
}
