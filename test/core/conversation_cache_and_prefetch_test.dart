import 'dart:async';

import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/chat/cache.dart';
import 'package:agy_client/core/chat/state.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/shell/sidebar/conversation_tile.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

Map<String, dynamic> _userStep(String text) => {
  'type': 'CORTEX_STEP_TYPE_USER_INPUT',
  'status': 'CORTEX_STEP_STATUS_DONE',
  'userInput': {
    'items': [
      {'text': text},
    ],
  },
};

Map<String, dynamic> _replyStep(
  String text, {
  String status = 'CORTEX_STEP_STATUS_DONE',
}) => {
  'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
  'status': status,
  'plannerResponse': {'response': text},
};

class _CacheTestController extends HermeticTestController {
  _CacheTestController({
    required super.backend,
    required this.rpcHandler,
  });

  final Future<Map<String, dynamic>> Function(
    String method,
    Map<String, dynamic> body,
  )
  rpcHandler;
  final List<({String method, Map<String, dynamic> body})> rpcCalls = [];

  ConversationState get state => conversationState;

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    rpcCalls.add((method: method, body: Map<String, dynamic>.of(body)));
    return rpcHandler(method, body);
  }
}

void main() {
  group('ConversationSnapshotCache LRU bounds', () {
    ChatStep step(int i) => ChatStep.fromJson(i, _replyStep('step-$i'));

    test('evicts least-recently-used entries by maxEntries and promotes on get', () {
      final cache = ConversationSnapshotCache(maxEntries: 2, maxTotalSteps: 100);
      cache.put(
        'a',
        ConversationSnapshot(serverContext: 1, steps: {0: step(0)}),
      );
      cache.put(
        'b',
        ConversationSnapshot(serverContext: 1, steps: {0: step(0)}),
      );
      // Promote 'a' to MRU.
      expect(cache.get('a', serverContext: 1), isNotNull);
      cache.put(
        'c',
        ConversationSnapshot(serverContext: 1, steps: {0: step(0)}),
      );
      expect(cache.length, 2);
      expect(cache.hasValid('a', serverContext: 1), isTrue);
      expect(cache.hasValid('b', serverContext: 1), isFalse);
      expect(cache.hasValid('c', serverContext: 1), isTrue);
    });

    test('enforces maxTotalSteps and skips oversized snapshots', () {
      final cache = ConversationSnapshotCache(maxEntries: 10, maxTotalSteps: 5);
      cache.put(
        'a',
        ConversationSnapshot(
          serverContext: 1,
          steps: {for (var i = 0; i < 3; i++) i: step(i)},
        ),
      );
      cache.put(
        'b',
        ConversationSnapshot(
          serverContext: 1,
          steps: {for (var i = 0; i < 3; i++) i: step(i)},
        ),
      );
      expect(cache.hasValid('a', serverContext: 1), isFalse);
      expect(cache.hasValid('b', serverContext: 1), isTrue);
      expect(cache.totalSteps, 3);

      // Oversized snapshot (> maxTotalSteps) is skipped without evicting 'b'.
      cache.put(
        'huge',
        ConversationSnapshot(
          serverContext: 1,
          steps: {for (var i = 0; i < 6; i++) i: step(i)},
        ),
      );
      expect(cache.hasValid('huge', serverContext: 1), isFalse);
      expect(cache.hasValid('b', serverContext: 1), isTrue);
      expect(cache.totalSteps, 3);
    });

    test('rejects and evicts snapshots from stale serverContext', () {
      final cache = ConversationSnapshotCache();
      cache.put(
        'a',
        ConversationSnapshot(serverContext: 1, steps: {0: step(0)}),
      );
      expect(cache.hasValid('a', serverContext: 2), isFalse);
      expect(cache.get('a', serverContext: 2), isNull);
      expect(cache.length, 0);
      expect(cache.totalSteps, 0);
    });
  });

  group('selectConversation cache, reconciliation, and invalidation', () {
    test('restores cached conversation immediately before revalidation RPC finishes', () async {
      final stepsById = <String, List<Map<String, dynamic>>>{
        'a': [_userStep('hi A'), _replyStep('reply A')],
        'b': [_userStep('hi B'), _replyStep('reply B')],
      };
      Completer<Map<String, dynamic>>? holdA;
      final backend = FakeNativeBackend(
        nativeLoaded: false,
        serverState: 'running',
        supportsEventWakeup: true,
        initialSettings: const ClientSettings(autoStartServer: false),
      );
      final ctrl = _CacheTestController(
        backend: backend,
        rpcHandler: (method, body) async {
          if (method == 'GetCascadeTrajectorySteps') {
            final id = body['cascadeId']?.toString() ?? '';
            if (id == 'a' && holdA != null) {
              final gate = holdA!;
              holdA = null;
              return gate.future;
            }
            return {'steps': stepsById[id] ?? const []};
          }
          if (method == 'GetCascadeTrajectoryGeneratorMetadata') {
            return {
              'generatorMetadata': [
                {
                  'stepIndices': [1],
                  'chatModel': {
                    'usage': {'inputTokens': 42, 'outputTokens': 11},
                  },
                },
              ],
            };
          }
          return const {};
        },
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      await ctrl.selectConversation('a');
      await pumpUntil(() => ctrl.state.stepTokenUsage.containsKey(1));
      await ctrl.selectConversation('b');
      expect(ctrl.activeSteps.map((s) => s.text), ['hi B', 'reply B']);

      // Hold server response for 'a', and mutate server to add a 3rd step.
      final gateA = Completer<Map<String, dynamic>>();
      holdA = gateA;
      final reselecting = ctrl.selectConversation('a');

      // Synchronously after selectConversation starts: cached steps + tokens
      // are already visible with loadingConversation == false!
      expect(ctrl.loadingConversation, isFalse);
      expect(ctrl.activeSteps.map((s) => s.text), ['hi A', 'reply A']);
      expect(ctrl.state.stepTokenUsage[1]?.inputTokens, 42);

      // Server finishes revalidation with updated step 1 and new step 2.
      gateA.complete({
        'steps': [
          _userStep('hi A'),
          _replyStep('reply A updated'),
          _userStep('follow-up'),
        ],
      });
      await reselecting;
      expect(ctrl.activeSteps.map((s) => s.text), [
        'hi A',
        'reply A updated',
        'follow-up',
      ]);
    });

    test('revalidation preserves live streamed steps and prunes stale trailing steps when idle', () async {
      final stepsById = <String, List<Map<String, dynamic>>>{
        'a': [_userStep('u0'), _replyStep('r0'), _userStep('u1')],
        'b': [_userStep('b0')],
      };
      Completer<Map<String, dynamic>>? holdA;
      final backend = FakeNativeBackend(
        nativeLoaded: false,
        serverState: 'running',
        supportsEventWakeup: true,
        initialSettings: const ClientSettings(autoStartServer: false),
      );
      final ctrl = _CacheTestController(
        backend: backend,
        rpcHandler: (method, body) async {
          if (method == 'GetCascadeTrajectorySteps') {
            final id = body['cascadeId']?.toString() ?? '';
            if (id == 'a' && holdA != null) {
              final gate = holdA!;
              holdA = null;
              return gate.future;
            }
            return {'steps': stepsById[id] ?? const []};
          }
          return const {};
        },
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      await ctrl.selectConversation('a');
      await ctrl.selectConversation('b');

      final gateA = Completer<Map<String, dynamic>>();
      holdA = gateA;
      final reselecting = ctrl.selectConversation('a');
      expect(ctrl.activeSteps, hasLength(3));

      // Live stream updates step 1 before revalidation completes.
      backend.enqueueEvent(
        CoreEvent(
          type: 'streamMessage',
          raw: {
            'streamId': 'agent_state',
            'payload': {
              'update': {
                'conversationId': 'a',
                'status': 'CASCADE_RUN_STATUS_IDLE',
                'mainTrajectoryUpdate': {
                  'stepsUpdate': {
                    'indices': [1],
                    'steps': [_replyStep('live stream r0')],
                  },
                },
              },
            },
          },
        ),
      );
      await pumpUntil(
        () => ctrl.activeSteps[1].text == 'live stream r0',
        budget: const Duration(seconds: 2),
      );

      // Revalidation returns stale r0 and only 2 steps (step 2 was removed).
      gateA.complete({
        'steps': [_userStep('u0'), _replyStep('r0')],
      });
      await reselecting;

      // Live stream step 1 is preserved, while stale trailing step 2 is pruned.
      expect(ctrl.activeSteps.map((s) => s.text), ['u0', 'live stream r0']);
    });

    test('invalidates cache on reload, delete, and memory pressure', () async {
      final backend = FakeNativeBackend(
        nativeLoaded: false,
        serverState: 'running',
        supportsEventWakeup: true,
        initialSettings: const ClientSettings(autoStartServer: false),
      );
      final ctrl = _CacheTestController(
        backend: backend,
        rpcHandler: (method, body) async {
          if (method == 'GetCascadeTrajectorySteps') {
            return {'steps': [_userStep('hi')]};
          }
          return const {};
        },
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      await ctrl.selectConversation('a');
      await ctrl.selectConversation('b');
      expect(ctrl.state.conversationCache.hasValid('a', serverContext: ctrl.serverContext), isTrue);

      ctrl.handleMemoryPressure();
      expect(ctrl.state.conversationCache.length, 0);

      await ctrl.selectConversation('a');
      expect(ctrl.state.conversationCache.hasValid('a', serverContext: ctrl.serverContext), isTrue);

      await ctrl.deleteConversation('a');
      expect(ctrl.state.conversationCache.hasValid('a', serverContext: ctrl.serverContext), isFalse);
    });

    test('openSplitConversation hydrates immediately from active or cached conversation', () async {
      final holdSplit = Completer<Map<String, dynamic>>();
      var holdNext = false;
      final backend = FakeNativeBackend(
        nativeLoaded: false,
        serverState: 'running',
        supportsEventWakeup: true,
        initialSettings: const ClientSettings(autoStartServer: false),
      );
      final ctrl = _CacheTestController(
        backend: backend,
        rpcHandler: (method, body) async {
          if (method == 'GetCascadeTrajectorySteps') {
            if (holdNext) {
              holdNext = false;
              return holdSplit.future;
            }
            return {'steps': [_userStep('cached split')]};
          }
          return const {};
        },
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      await ctrl.selectConversation('a');
      await ctrl.selectConversation('b');
      holdNext = true;
      final opening = ctrl.openSplitConversation('a');

      // Immediately hydrated from LRU cache before split RPC completes.
      expect(ctrl.splitSteps.map((s) => s.text), ['cached split']);
      holdSplit.complete({'steps': [_userStep('cached split'), _replyStep('new')]});
      await opening;
      expect(ctrl.splitSteps.map((s) => s.text), ['cached split', 'new']);
    });
  });

  group('hover prefetch and in-flight deduplication', () {
    test('prefetch warms cache and selectConversation joins in-flight prefetch without duplicate RPC', () async {
      final gate = Completer<Map<String, dynamic>>();
      var stepRpcCount = 0;
      final backend = FakeNativeBackend(
        nativeLoaded: false,
        serverState: 'running',
        supportsEventWakeup: true,
        initialSettings: const ClientSettings(autoStartServer: false),
      );
      final ctrl = _CacheTestController(
        backend: backend,
        rpcHandler: (method, body) async {
          if (method == 'GetCascadeTrajectorySteps' &&
              body['cascadeId'] == 'cold-1') {
            stepRpcCount++;
            return gate.future;
          }
          return const {};
        },
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      final prefetching = ctrl.prefetchConversation('cold-1');
      final selecting = ctrl.selectConversation('cold-1');

      // Only ONE GetCascadeTrajectorySteps RPC was issued for both calls.
      expect(stepRpcCount, 1);

      gate.complete({'steps': [_userStep('warmed'), _replyStep('fast')]});
      await Future.wait([prefetching, selecting]);

      expect(stepRpcCount, 1);
      expect(ctrl.activeSteps.map((s) => s.text), ['warmed', 'fast']);
    });

    testWidgets('sidebar tile hover prefetches after debounce and cancels cleanly on exit', (
      tester,
    ) async {
      var stepRpcCount = 0;
      final backend = FakeNativeBackend(
        nativeLoaded: false,
        serverState: 'running',
        supportsEventWakeup: true,
        initialSettings: const ClientSettings(autoStartServer: false),
      );
      final ctrl = _CacheTestController(
        backend: backend,
        rpcHandler: (method, body) async {
          if (method == 'GetCascadeTrajectorySteps') {
            stepRpcCount++;
            return {'steps': [_userStep('hovered')]};
          }
          return const {};
        },
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      const item = ConversationSummary(
        cascadeId: 'hover-chat',
        trajectoryId: 'hover-chat',
        title: 'Hover Chat',
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 240,
                child: SidebarConversationTile(
                  controller: ctrl,
                  item: item,
                  selected: false,
                  onTap: () {},
                  onTogglePin: () {},
                  onRename: () {},
                  onFork: () {},
                  onCopyMarkdown: () {},
                  onDelete: (_) {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: Offset.zero);
      await tester.pump();

      // Quick pass-over (< 180ms) must NOT trigger prefetch.
      await mouse.moveTo(tester.getCenter(find.text('Hover Chat')));
      await tester.pump(const Duration(milliseconds: 80));
      await mouse.moveTo(Offset.zero);
      await tester.pump(const Duration(milliseconds: 250));
      expect(stepRpcCount, 0);

      // Sustained hover (>= 180ms) triggers prefetch and populates cache.
      await mouse.moveTo(tester.getCenter(find.text('Hover Chat')));
      await tester.pump(const Duration(milliseconds: 220));
      await tester.pump();
      expect(stepRpcCount, 1);
      expect(
        ctrl.state.conversationCache.hasValid(
          'hover-chat',
          serverContext: ctrl.serverContext,
        ),
        isTrue,
      );
    });
  });
}
