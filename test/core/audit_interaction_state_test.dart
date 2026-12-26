import 'dart:async';
import 'dart:io';

import 'package:agy_client/core/agy_controller.dart';
import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/updates/backend.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _InteractionBackend extends FakeNativeBackend {
  _InteractionBackend()
    : super(serverState: 'running', supportsEventWakeup: true);

  void emitAgentState(
    String cascadeId,
    Map<String, dynamic> step, {
    int stepIndex = 5,
    bool split = false,
  }) {
    enqueueEvent(
      CoreEvent(
        type: 'streamMessage',
        raw: {
          'streamId': split ? 'agent_state_split' : 'agent_state',
          'payload': {
            'update': {
              'conversationId': cascadeId,
              'mainTrajectoryUpdate': {
                'stepsUpdate': {
                  'indices': [stepIndex],
                  'steps': [step],
                },
              },
            },
          },
        },
      ),
    );
  }
}

class _InteractionController extends AgyController {
  _InteractionController({
    required _InteractionBackend backend,
    Map<String, Future<Map<String, dynamic>> Function(Map<String, dynamic>)>?
    handlers,
    DateTime Function()? interactionNow,
  }) : this._(
         _createTempDir(),
         backend: backend,
         handlers: handlers,
         interactionNow: interactionNow,
       );

  _InteractionController._(
    this._tempDir, {
    required _InteractionBackend backend,
    Map<String, Future<Map<String, dynamic>> Function(Map<String, dynamic>)>?
    handlers,
    super.interactionNow,
  }) : _handlers = handlers ?? {},
       super(
         backend: backend,
         watchSettings: false,
         readAlphaGateState: () async => backend.getAlphaGateState(),
         readLocalBackends: (active, discovered, root) async =>
             readLocalBackendFiles(active, discovered, root),
         geminiConfigFile: p.join(_tempDir.path, 'gemini.json'),
         managedBackendsDir: p.join(_tempDir.path, 'backends'),
       );

  final Directory _tempDir;
  final Map<
    String,
    Future<Map<String, dynamic>> Function(Map<String, dynamic>)
  >
  _handlers;
  final List<(String method, Map<String, dynamic> body)> calls = [];

  static Directory _createTempDir() {
    final directory = Directory.systemTemp.createTempSync('agy-interaction-');
    addTearDown(() => directory.deleteSync(recursive: true));
    return directory;
  }

  int get handleCount =>
      calls.where((c) => c.$1 == 'HandleCascadeUserInteraction').length;

  int get trajectoryStepsCalls =>
      calls.where((c) => c.$1 == 'GetCascadeTrajectorySteps').length;

  @override
  Map<String, String> get gitEnvironment => hermeticGitEnvironment;

  @override
  Future<void> refreshWslDistros() async {}

  @override
  Future<void> initialize({String? dataDir}) =>
      super.initialize(dataDir: dataDir ?? _tempDir.path);

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    calls.add((method, Map<String, dynamic>.from(body)));
    final handler = _handlers[method];
    if (handler != null) return handler(body);
    return const {};
  }
}

Map<String, dynamic> _cmdStep({
  required String status,
  Map<String, dynamic>? requestedInteraction,
  String commandLine = 'echo test',
  String stdout = '',
  int? exitCode,
}) => {
  'type': 'CORTEX_STEP_TYPE_RUN_COMMAND',
  'status': status,
  'runCommand': {
    'commandLine': commandLine,
    if (stdout.isNotEmpty) 'stdout': stdout,
    'exitCode': ?exitCode,
  },
  'requestedInteraction': ?requestedInteraction,
};

const _reqA = {
  'permission': {'path': '/a'},
};
const _reqB = {
  'permission': {'path': '/b'},
};
const _reqC = {
  'permission': {'path': '/c'},
};

Future<void> _waitUntil(bool Function() condition, {String? reason}) async {
  final sw = Stopwatch()..start();
  while (!condition()) {
    if (sw.elapsed > const Duration(seconds: 10)) {
      fail('Timed out waiting for condition${reason == null ? '' : ': $reason'}');
    }
    await Future<void>.delayed(Duration.zero);
  }
}

ChatStep? _mainStep(AgyController ctrl, int index) =>
    ctrl.activeSteps.where((s) => s.index == index).firstOrNull;

ChatStep? _splitStep(AgyController ctrl, int index) =>
    ctrl.splitSteps.where((s) => s.index == index).firstOrNull;

Future<(_InteractionBackend, _InteractionController)> _start({
  Map<String, Future<Map<String, dynamic>> Function(Map<String, dynamic>)>?
  handlers,
  DateTime Function()? interactionNow,
  bool openMain = true,
  bool openSplit = false,
  String cascadeId = 'cid-1',
}) async {
  final backend = _InteractionBackend();
  final ctrl = _InteractionController(
    backend: backend,
    handlers: handlers,
    interactionNow: interactionNow,
  );
  addTearDown(ctrl.dispose);
  await ctrl.initialize();
  if (openMain) await ctrl.selectConversation(cascadeId);
  if (openSplit) await ctrl.openSplitConversation(cascadeId);
  return (backend, ctrl);
}

void main() {
  test('second click after successful allow sends nothing', () async {
    final (backend, ctrl) = await _start();
    backend.emitAgentState(
      'cid-1',
      _cmdStep(
        status: 'CORTEX_STEP_STATUS_WAITING',
        requestedInteraction: _reqA,
      ),
    );
    await _waitUntil(() => _mainStep(ctrl, 5)?.waitingForInteraction == true);

    await ctrl.respondToInteraction(
      cascadeId: 'cid-1',
      stepIndex: 5,
      interactionPayload: {
        'runCommand': {'confirm': true},
      },
    );
    expect(ctrl.isInteractionPending('cid-1', 5), isFalse);
    expect(ctrl.isInteractionAnswered('cid-1', 5), isTrue);

    // Same RUNNING payload reappears after successful Allow in the same context.
    backend.emitAgentState(
      'cid-1',
      _cmdStep(
        status: 'CORTEX_STEP_STATUS_RUNNING',
        requestedInteraction: _reqA,
        stdout: 'partial',
      ),
    );
    await _waitUntil(() => _mainStep(ctrl, 5)?.codeOrOutput == 'partial');

    await ctrl.respondToInteraction(
      cascadeId: 'cid-1',
      stepIndex: 5,
      interactionPayload: {
        'runCommand': {'confirm': false},
      },
    );

    expect(ctrl.handleCount, 1);
    expect(ctrl.isInteractionAnswered('cid-1', 5), isTrue);
    expect(_mainStep(ctrl, 5)?.waitingForInteraction, isFalse);
  });

  test('server stop clears pending and answered interactions and notifies listeners', () async {
    final gate = Completer<Map<String, dynamic>>();
    var notifiedAfterStop = 0;
    final (backend, ctrl) = await _start(
      handlers: {
        'GetCascadeTrajectory': (_) async => {'trajectoryId': 'traj-1'},
        'HandleCascadeUserInteraction': (body) {
          final step = (body['interaction'] as Map)['stepIndex'];
          return step == 5 ? gate.future : Future.value(const {});
        },
      },
    );
    await ctrl.respondToInteraction(
      cascadeId: 'cid-1',
      stepIndex: 6,
      interactionPayload: {
        'runCommand': {'confirm': true},
      },
    );
    expect(ctrl.isInteractionAnswered('cid-1', 6), isTrue);

    final pendingRpc = ctrl.respondToInteraction(
      cascadeId: 'cid-1',
      stepIndex: 5,
      interactionPayload: {
        'runCommand': {'confirm': true},
      },
    );
    expect(ctrl.isInteractionPending('cid-1', 5), isTrue);

    ctrl.mainConversationChanges.addListener(() => notifiedAfterStop++);
    ctrl.stopServer();
    expect(ctrl.isInteractionPending('cid-1', 5), isFalse);
    expect(ctrl.isInteractionAnswered('cid-1', 6), isFalse);
    expect(notifiedAfterStop, greaterThan(0));

    gate.complete(const {});
    await pendingRpc;
    expect(ctrl.isInteractionPending('cid-1', 5), isFalse);
    expect(ctrl.isInteractionAnswered('cid-1', 5), isFalse);
  });

  test(
    'failed RPC keeps error visible and allows retry even if RUNNING arrives in flight',
    () async {
      final firstGate = Completer<Map<String, dynamic>>();
      var attempt = 0;
      final (backend, ctrl) = await _start(
        handlers: {
          'GetCascadeTrajectory': (_) async => {'trajectoryId': 'traj-1'},
          'HandleCascadeUserInteraction': (_) {
            attempt++;
            if (attempt == 1) return firstGate.future;
            return Future.value(const {});
          },
        },
      );
      backend.emitAgentState(
        'cid-1',
        _cmdStep(
          status: 'CORTEX_STEP_STATUS_WAITING',
          requestedInteraction: _reqA,
        ),
      );
      await _waitUntil(() => _mainStep(ctrl, 5)?.waitingForInteraction == true);

      final first = ctrl.respondToInteraction(
        cascadeId: 'cid-1',
        stepIndex: 5,
        interactionPayload: {
          'runCommand': {'confirm': true},
        },
      );
      expect(ctrl.isInteractionPending('cid-1', 5), isTrue);

      backend.emitAgentState(
        'cid-1',
        _cmdStep(
          status: 'CORTEX_STEP_STATUS_RUNNING',
          requestedInteraction: _reqA,
          stdout: 'running',
        ),
      );
      await _waitUntil(() => _mainStep(ctrl, 5)?.codeOrOutput == 'running');

      firstGate.completeError(StateError('rpc exploded'));
      await first;

      expect(ctrl.lastError, contains('rpc exploded'));
      expect(ctrl.isInteractionPending('cid-1', 5), isFalse);
      expect(_mainStep(ctrl, 5)?.waitingForInteraction, isTrue);

      await ctrl.respondToInteraction(
        cascadeId: 'cid-1',
        stepIndex: 5,
        interactionPayload: {
          'runCommand': {'confirm': true},
        },
      );
      expect(ctrl.handleCount, 2);
    },
  );

  test(
    'DONE in split pane and late RUNNING in main pane do not allow opposite response',
    () async {
      final (backend, ctrl) = await _start(openMain: true, openSplit: true);
      final waiting = _cmdStep(
        status: 'CORTEX_STEP_STATUS_WAITING',
        requestedInteraction: _reqA,
      );
      backend.emitAgentState('cid-1', waiting, split: false);
      backend.emitAgentState('cid-1', waiting, split: true);
      await _waitUntil(
        () =>
            _mainStep(ctrl, 5)?.waitingForInteraction == true &&
            _splitStep(ctrl, 5)?.waitingForInteraction == true,
      );

      await ctrl.respondToInteraction(
        cascadeId: 'cid-1',
        stepIndex: 5,
        interactionPayload: {
          'runCommand': {'confirm': true},
        },
      );
      expect(ctrl.handleCount, 1);

      backend.emitAgentState(
        'cid-1',
        _cmdStep(
          status: 'CORTEX_STEP_STATUS_DONE',
          requestedInteraction: _reqA,
          stdout: 'done',
        ),
        split: true,
      );
      await _waitUntil(() => _splitStep(ctrl, 5)?.codeOrOutput == 'done');

      backend.emitAgentState(
        'cid-1',
        _cmdStep(
          status: 'CORTEX_STEP_STATUS_RUNNING',
          requestedInteraction: _reqA,
          stdout: 'late',
        ),
        split: false,
      );
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      expect(_mainStep(ctrl, 5)?.waitingForInteraction, isFalse);
      await ctrl.respondToInteraction(
        cascadeId: 'cid-1',
        stepIndex: 5,
        interactionPayload: {
          'runCommand': {'confirm': false},
        },
      );
      expect(ctrl.handleCount, 1);
    },
  );

  test(
    'late RUNNING from previous request B after A->DONE->B(resumed)->C does not reset C or permit duplicate RPC',
    () async {
      Completer<Map<String, dynamic>>? gateC;
      var callNo = 0;
      final (backend, ctrl) = await _start(
        openMain: true,
        openSplit: true,
        handlers: {
          'GetCascadeTrajectory': (_) async => {'trajectoryId': 'traj-1'},
          'HandleCascadeUserInteraction': (_) {
            callNo++;
            if (callNo == 3) return gateC!.future;
            return Future.value(const {});
          },
        },
      );

      // A -> Allow -> DONE
      backend.emitAgentState(
        'cid-1',
        _cmdStep(
          status: 'CORTEX_STEP_STATUS_WAITING',
          requestedInteraction: _reqA,
        ),
      );
      await _waitUntil(
        () => _mainStep(ctrl, 5)?.requestedInteraction?['permission']?['path'] == '/a',
      );
      await ctrl.respondToInteraction(
        cascadeId: 'cid-1',
        stepIndex: 5,
        interactionPayload: {'permission': {'allow': true}},
      );
      backend.emitAgentState(
        'cid-1',
        _cmdStep(
          status: 'CORTEX_STEP_STATUS_DONE',
          requestedInteraction: _reqA,
        ),
      );
      await _waitUntil(
        () => ChatStep.isTerminalStepStatus(_mainStep(ctrl, 5)?.status ?? ''),
      );

      // B -> Allow (resumed without terminal event)
      backend.emitAgentState(
        'cid-1',
        _cmdStep(
          status: 'CORTEX_STEP_STATUS_WAITING',
          requestedInteraction: _reqB,
        ),
      );
      backend.emitAgentState(
        'cid-1',
        _cmdStep(
          status: 'CORTEX_STEP_STATUS_WAITING',
          requestedInteraction: _reqB,
        ),
        split: true,
      );
      await _waitUntil(
        () =>
            _mainStep(ctrl, 5)?.requestedInteraction?['permission']?['path'] ==
                '/b' &&
            _splitStep(ctrl, 5)?.requestedInteraction?['permission']?['path'] ==
                '/b',
      );
      await ctrl.respondToInteraction(
        cascadeId: 'cid-1',
        stepIndex: 5,
        interactionPayload: {'permission': {'allow': true}},
      );
      backend.emitAgentState(
        'cid-1',
        _cmdStep(
          status: 'CORTEX_STEP_STATUS_RUNNING',
          requestedInteraction: _reqB,
        ),
      );
      await Future<void>.delayed(Duration.zero);

      // C arrives in both panes, start RPC for C.
      final stepC = _cmdStep(
        status: 'CORTEX_STEP_STATUS_WAITING',
        requestedInteraction: _reqC,
      );
      backend.emitAgentState('cid-1', stepC, split: false);
      backend.emitAgentState('cid-1', stepC, split: true);
      await _waitUntil(
        () =>
            _mainStep(ctrl, 5)?.requestedInteraction?['permission']?['path'] ==
                '/c' &&
            _splitStep(ctrl, 5)?.requestedInteraction?['permission']?['path'] ==
                '/c',
      );

      gateC = Completer<Map<String, dynamic>>();
      final rpcC = ctrl.respondToInteraction(
        cascadeId: 'cid-1',
        stepIndex: 5,
        interactionPayload: {'permission': {'allow': true}},
      );
      expect(ctrl.isInteractionPending('cid-1', 5), isTrue);

      // Late RUNNING from B hits both main and split panes.
      final lateB = _cmdStep(
        status: 'CORTEX_STEP_STATUS_RUNNING',
        requestedInteraction: _reqB,
        stdout: 'late-b',
      );
      backend.emitAgentState('cid-1', lateB, split: false);
      backend.emitAgentState('cid-1', lateB, split: true);
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      expect(ctrl.isInteractionPending('cid-1', 5), isTrue);
      expect(
        _mainStep(ctrl, 5)?.requestedInteraction?['permission']?['path'],
        '/c',
      );
      expect(
        _splitStep(ctrl, 5)?.requestedInteraction?['permission']?['path'],
        '/c',
      );

      gateC.complete(const {});
      await rpcC;

      // Late RUNNING from B after C completed still must not reset C or permit duplicate RPC.
      backend.emitAgentState('cid-1', lateB, split: false);
      backend.emitAgentState('cid-1', lateB, split: true);
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      expect(
        _mainStep(ctrl, 5)?.requestedInteraction?['permission']?['path'],
        '/c',
      );
      expect(
        _splitStep(ctrl, 5)?.requestedInteraction?['permission']?['path'],
        '/c',
      );
      await ctrl.respondToInteraction(
        cascadeId: 'cid-1',
        stepIndex: 5,
        interactionPayload: {'permission': {'allow': false}},
      );
      expect(ctrl.handleCount, 3);
    },
  );

  test(
    'repeated DONE before request replacement preserves step stdout',
    () async {
      final (backend, ctrl) = await _start();
      backend.emitAgentState(
        'cid-1',
        _cmdStep(
          status: 'CORTEX_STEP_STATUS_WAITING',
          requestedInteraction: _reqA,
        ),
      );
      await _waitUntil(() => _mainStep(ctrl, 5)?.waitingForInteraction == true);
      await ctrl.respondToInteraction(
        cascadeId: 'cid-1',
        stepIndex: 5,
        interactionPayload: {
          'runCommand': {'confirm': true},
        },
      );

      backend.emitAgentState(
        'cid-1',
        _cmdStep(
          status: 'CORTEX_STEP_STATUS_DONE',
          requestedInteraction: _reqA,
          stdout: '',
        ),
      );
      await _waitUntil(
        () => ChatStep.isTerminalStepStatus(_mainStep(ctrl, 5)?.status ?? ''),
      );

      backend.emitAgentState(
        'cid-1',
        _cmdStep(
          status: 'CORTEX_STEP_STATUS_DONE',
          requestedInteraction: _reqA,
          stdout: 'command output',
        ),
      );
      await _waitUntil(
        () => _mainStep(ctrl, 5)?.codeOrOutput == 'command output',
      );

      // A repeated DONE omitting stdout must not wipe previously received stdout.
      backend.emitAgentState(
        'cid-1',
        _cmdStep(
          status: 'CORTEX_STEP_STATUS_DONE',
          requestedInteraction: _reqA,
          stdout: '',
        ),
      );
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(_mainStep(ctrl, 5)?.codeOrOutput, 'command output');
    },
  );

  test(
    'timeout 30s triggers forced trajectory refresh and clears stale answered state',
    () async {
      var now = DateTime.utc(2026, 12, 22, 12, 0, 0);
      final staleRunning = _cmdStep(
        status: 'CORTEX_STEP_STATUS_RUNNING',
        requestedInteraction: _reqA,
      );
      final (backend, ctrl) = await _start(
        interactionNow: () => now,
        handlers: {
          'GetCascadeTrajectorySteps': (_) async => {
            'steps': [
              for (var i = 0; i < 5; i++)
                _cmdStep(status: 'CORTEX_STEP_STATUS_DONE'),
              staleRunning,
            ],
          },
        },
      );
      backend.emitAgentState('cid-1', staleRunning);
      await _waitUntil(() => _mainStep(ctrl, 5)?.waitingForInteraction == true);
      final baselineRefreshes = ctrl.trajectoryStepsCalls;

      await ctrl.respondToInteraction(
        cascadeId: 'cid-1',
        stepIndex: 5,
        interactionPayload: {
          'runCommand': {'confirm': true},
        },
      );
      expect(ctrl.isInteractionAnswered('cid-1', 5), isTrue);

      // Re-deliver stale RUNNING while answered -> stays suppressed.
      backend.emitAgentState(
        'cid-1',
        _cmdStep(
          status: 'CORTEX_STEP_STATUS_RUNNING',
          requestedInteraction: _reqA,
          stdout: 'still waiting',
        ),
      );
      await _waitUntil(
        () => _mainStep(ctrl, 5)?.codeOrOutput == 'still waiting',
      );
      expect(_mainStep(ctrl, 5)?.waitingForInteraction, isFalse);

      // At 29s nothing refreshes or expires.
      now = now.add(const Duration(seconds: 29));
      await ctrl.checkExpiredAnsweredInteractions();
      expect(ctrl.trajectoryStepsCalls, baselineRefreshes);
      expect(ctrl.isInteractionAnswered('cid-1', 5), isTrue);

      // At 30s forced refresh runs and stale step becomes retryable.
      now = now.add(const Duration(seconds: 1));
      await ctrl.checkExpiredAnsweredInteractions();
      expect(ctrl.trajectoryStepsCalls, baselineRefreshes + 1);
      expect(ctrl.isInteractionAnswered('cid-1', 5), isFalse);
      expect(_mainStep(ctrl, 5)?.waitingForInteraction, isTrue);

      await ctrl.respondToInteraction(
        cascadeId: 'cid-1',
        stepIndex: 5,
        interactionPayload: {
          'runCommand': {'confirm': true},
        },
      );
      expect(ctrl.handleCount, 2);
    },
  );

  test(
    'stale RPC from previous serverContext cannot clear pending state of new RPC on same step',
    () async {
      final gate1 = Completer<Map<String, dynamic>>();
      final gate2 = Completer<Map<String, dynamic>>();
      var callNo = 0;
      final (backend, ctrl) = await _start(
        handlers: {
          'GetCascadeTrajectory': (_) async => {'trajectoryId': 'traj-1'},
          'HandleCascadeUserInteraction': (_) {
            callNo++;
            return callNo == 1 ? gate1.future : gate2.future;
          },
        },
      );

      final rpc1 = ctrl.respondToInteraction(
        cascadeId: 'cid-1',
        stepIndex: 5,
        interactionPayload: {
          'runCommand': {'confirm': true},
        },
      );
      expect(ctrl.isInteractionPending('cid-1', 5), isTrue);
      await _waitUntil(() => ctrl.handleCount == 1);

      ctrl.startServer();
      await _waitUntil(() => ctrl.serverStatus.isRunning);
      expect(ctrl.isInteractionPending('cid-1', 5), isFalse);

      final rpc2 = ctrl.respondToInteraction(
        cascadeId: 'cid-1',
        stepIndex: 5,
        interactionPayload: {
          'runCommand': {'confirm': true},
        },
      );
      expect(ctrl.isInteractionPending('cid-1', 5), isTrue);
      await _waitUntil(() => ctrl.handleCount == 2);

      var notifiedByOldRpc = 0;
      ctrl.mainConversationChanges.addListener(() => notifiedByOldRpc++);

      gate1.complete(const {});
      await rpc1;

      expect(ctrl.isInteractionPending('cid-1', 5), isTrue);
      expect(ctrl.isInteractionAnswered('cid-1', 5), isFalse);
      expect(notifiedByOldRpc, 0);

      await ctrl.respondToInteraction(
        cascadeId: 'cid-1',
        stepIndex: 5,
        interactionPayload: {
          'runCommand': {'confirm': false},
        },
      );
      expect(ctrl.handleCount, 2);

      gate2.complete(const {});
      await rpc2;
      expect(ctrl.isInteractionPending('cid-1', 5), isFalse);
      expect(ctrl.isInteractionAnswered('cid-1', 5), isTrue);
    },
  );

  test(
    'revertToStep clears interaction state for reverted steps and mergeTrajectoryHistory keeps suppressed steps',
    () async {
      final postRevertStep5 = _cmdStep(
        status: 'CORTEX_STEP_STATUS_RUNNING',
        requestedInteraction: _reqA,
      );
      var afterRevert = false;
      final (backend, ctrl) = await _start(
        handlers: {
          'GetCascadeTrajectorySteps': (body) async {
            if (!afterRevert) {
              return {
                'steps': [
                  for (var i = 0; i < 8; i++)
                    i == 3
                        ? _cmdStep(
                            status: 'CORTEX_STEP_STATUS_WAITING',
                            requestedInteraction: _reqA,
                          )
                        : i == 7
                        ? _cmdStep(
                            status: 'CORTEX_STEP_STATUS_RUNNING',
                            requestedInteraction: _reqA,
                          )
                        : _cmdStep(status: 'CORTEX_STEP_STATUS_DONE'),
                ],
              };
            }
            return {
              'steps': [
                for (var i = 0; i < 5; i++)
                  i == 3
                      ? _cmdStep(
                          status: 'CORTEX_STEP_STATUS_WAITING',
                          requestedInteraction: _reqA,
                        )
                      : _cmdStep(status: 'CORTEX_STEP_STATUS_DONE'),
                postRevertStep5,
              ],
            };
          },
          'RevertToCascadeStep': (_) async {
            afterRevert = true;
            return const {};
          },
        },
      );

      // Step 3 (< revert index) answered.
      backend.emitAgentState(
        'cid-1',
        _cmdStep(
          status: 'CORTEX_STEP_STATUS_WAITING',
          requestedInteraction: _reqA,
        ),
        stepIndex: 3,
      );
      await _waitUntil(() => _mainStep(ctrl, 3)?.waitingForInteraction == true);
      await ctrl.respondToInteraction(
        cascadeId: 'cid-1',
        stepIndex: 3,
        interactionPayload: {
          'runCommand': {'confirm': true},
        },
      );
      expect(ctrl.isInteractionAnswered('cid-1', 3), isTrue);

      // Step 5 (>= revert index) answered and finished with DONE(reqA).
      backend.emitAgentState(
        'cid-1',
        _cmdStep(
          status: 'CORTEX_STEP_STATUS_WAITING',
          requestedInteraction: _reqA,
        ),
        stepIndex: 5,
      );
      await _waitUntil(() => _mainStep(ctrl, 5)?.waitingForInteraction == true);
      await ctrl.respondToInteraction(
        cascadeId: 'cid-1',
        stepIndex: 5,
        interactionPayload: {
          'runCommand': {'confirm': true},
        },
      );
      backend.emitAgentState(
        'cid-1',
        _cmdStep(
          status: 'CORTEX_STEP_STATUS_DONE',
          requestedInteraction: _reqA,
        ),
        stepIndex: 5,
      );
      await _waitUntil(
        () => ChatStep.isTerminalStepStatus(_mainStep(ctrl, 5)?.status ?? ''),
      );

      // Step 7: A -> DONE -> B, then open split pane whose initial snapshot still has stale RUNNING(reqA).
      backend.emitAgentState(
        'cid-1',
        _cmdStep(
          status: 'CORTEX_STEP_STATUS_WAITING',
          requestedInteraction: _reqA,
        ),
        stepIndex: 7,
      );
      await _waitUntil(() => _mainStep(ctrl, 7)?.waitingForInteraction == true);
      await ctrl.respondToInteraction(
        cascadeId: 'cid-1',
        stepIndex: 7,
        interactionPayload: {
          'runCommand': {'confirm': true},
        },
      );
      backend.emitAgentState(
        'cid-1',
        _cmdStep(
          status: 'CORTEX_STEP_STATUS_DONE',
          requestedInteraction: _reqA,
        ),
        stepIndex: 7,
      );
      backend.emitAgentState(
        'cid-1',
        _cmdStep(
          status: 'CORTEX_STEP_STATUS_WAITING',
          requestedInteraction: _reqB,
        ),
        stepIndex: 7,
      );
      await _waitUntil(
        () =>
            _mainStep(ctrl, 7)?.requestedInteraction?['permission']?['path'] ==
            '/b',
      );
      await ctrl.openSplitConversation('cid-1');
      final splitStep7 = _splitStep(ctrl, 7);
      expect(splitStep7, isNotNull);
      expect(splitStep7?.waitingForInteraction, isFalse);

      // Revert to step 5 -> step 5 state cleared while step 3 stays answered.
      final reverted = await ctrl.revertToStep(5);
      expect(reverted, isTrue);
      expect(ctrl.isInteractionAnswered('cid-1', 3), isTrue);
      expect(ctrl.isInteractionAnswered('cid-1', 5), isFalse);
      expect(_mainStep(ctrl, 5)?.waitingForInteraction, isTrue);

      await ctrl.respondToInteraction(
        cascadeId: 'cid-1',
        stepIndex: 5,
        interactionPayload: {
          'runCommand': {'confirm': true},
        },
      );
      expect(ctrl.handleCount, 4);
    },
  );

  test(
    'late DONE from previous request A does not overwrite DONE from B or mirror across panes',
    () async {
      final (backend, ctrl) = await _start(openMain: true, openSplit: true);

      // A -> Allow -> DONE(reqA, stdout: '')
      backend.emitAgentState(
        'cid-1',
        _cmdStep(
          status: 'CORTEX_STEP_STATUS_WAITING',
          requestedInteraction: _reqA,
        ),
      );
      await _waitUntil(() => _mainStep(ctrl, 5)?.waitingForInteraction == true);
      await ctrl.respondToInteraction(
        cascadeId: 'cid-1',
        stepIndex: 5,
        interactionPayload: {
          'runCommand': {'confirm': true},
        },
      );
      backend.emitAgentState(
        'cid-1',
        _cmdStep(
          status: 'CORTEX_STEP_STATUS_DONE',
          requestedInteraction: _reqA,
        ),
      );
      await _waitUntil(
        () => ChatStep.isTerminalStepStatus(_mainStep(ctrl, 5)?.status ?? ''),
      );

      // B -> Allow -> DONE(reqB, stdout: '') in both main and split panes.
      final waitB = _cmdStep(
        status: 'CORTEX_STEP_STATUS_WAITING',
        requestedInteraction: _reqB,
      );
      backend.emitAgentState('cid-1', waitB, split: false);
      backend.emitAgentState('cid-1', waitB, split: true);
      await _waitUntil(
        () =>
            _mainStep(ctrl, 5)?.requestedInteraction?['permission']?['path'] ==
                '/b' &&
            _splitStep(ctrl, 5)?.requestedInteraction?['permission']?['path'] ==
                '/b',
      );
      await ctrl.respondToInteraction(
        cascadeId: 'cid-1',
        stepIndex: 5,
        interactionPayload: {
          'runCommand': {'confirm': true},
        },
      );
      final doneB = _cmdStep(
        status: 'CORTEX_STEP_STATUS_DONE',
        requestedInteraction: _reqB,
      );
      backend.emitAgentState('cid-1', doneB, split: false);
      backend.emitAgentState('cid-1', doneB, split: true);
      await _waitUntil(
        () =>
            ChatStep.isTerminalStepStatus(_mainStep(ctrl, 5)?.status ?? '') &&
            ChatStep.isTerminalStepStatus(_splitStep(ctrl, 5)?.status ?? ''),
      );

      // Late DONE(reqA, stdout: 'old-a') must be ignored and must not mirror to split.
      backend.emitAgentState(
        'cid-1',
        _cmdStep(
          status: 'CORTEX_STEP_STATUS_DONE',
          requestedInteraction: _reqA,
          stdout: 'old-a',
        ),
        split: false,
      );
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      expect(_mainStep(ctrl, 5)?.codeOrOutput, isEmpty);
      expect(
        _mainStep(ctrl, 5)?.requestedInteraction?['permission']?['path'],
        '/b',
      );
      expect(_splitStep(ctrl, 5)?.codeOrOutput, isEmpty);
      expect(
        _splitStep(ctrl, 5)?.requestedInteraction?['permission']?['path'],
        '/b',
      );
    },
  );

  test(
    'sparse repeated DONE omitting exitCode and stdout preserves previously received stdout',
    () async {
      final (backend, ctrl) = await _start();
      backend.emitAgentState(
        'cid-1',
        _cmdStep(
          status: 'CORTEX_STEP_STATUS_WAITING',
          requestedInteraction: _reqA,
        ),
      );
      await _waitUntil(() => _mainStep(ctrl, 5)?.waitingForInteraction == true);
      await ctrl.respondToInteraction(
        cascadeId: 'cid-1',
        stepIndex: 5,
        interactionPayload: {
          'runCommand': {'confirm': true},
        },
      );

      backend.emitAgentState(
        'cid-1',
        _cmdStep(
          status: 'CORTEX_STEP_STATUS_DONE',
          requestedInteraction: _reqA,
          stdout: 'ok',
          exitCode: 0,
        ),
      );
      await _waitUntil(() => _mainStep(ctrl, 5)?.codeOrOutput == 'ok');

      backend.emitAgentState(
        'cid-1',
        _cmdStep(
          status: 'CORTEX_STEP_STATUS_DONE',
          requestedInteraction: _reqA,
        ),
      );
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      expect(_mainStep(ctrl, 5)?.codeOrOutput, 'ok');
      expect(_mainStep(ctrl, 5)?.exitCode, 0);
    },
  );

  test(
    'RUNNING without requestedInteraction while RPC is pending preserves card for retry on failure',
    () async {
      final gate = Completer<Map<String, dynamic>>();
      final (backend, ctrl) = await _start(
        handlers: {
          'GetCascadeTrajectory': (_) async => {'trajectoryId': 'traj-1'},
          'HandleCascadeUserInteraction': (_) => gate.future,
        },
      );
      backend.emitAgentState(
        'cid-1',
        _cmdStep(
          status: 'CORTEX_STEP_STATUS_WAITING',
          requestedInteraction: _reqA,
        ),
      );
      await _waitUntil(() => _mainStep(ctrl, 5)?.waitingForInteraction == true);

      final rpc = ctrl.respondToInteraction(
        cascadeId: 'cid-1',
        stepIndex: 5,
        interactionPayload: {
          'runCommand': {'confirm': true},
        },
      );
      expect(ctrl.isInteractionPending('cid-1', 5), isTrue);

      backend.emitAgentState(
        'cid-1',
        _cmdStep(status: 'CORTEX_STEP_STATUS_RUNNING', stdout: 'in-flight'),
      );
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      gate.completeError(StateError('boom'));
      await rpc;

      expect(ctrl.lastError, contains('boom'));
      expect(ctrl.isInteractionPending('cid-1', 5), isFalse);
      expect(_mainStep(ctrl, 5)?.waitingForInteraction, isTrue);
      expect(
        _mainStep(ctrl, 5)?.requestedInteraction?['permission']?['path'],
        '/a',
      );
    },
  );

  test(
    'updated explicit WAITING on already answered step does not set WAITING status or send notification',
    () async {
      final (backend, ctrl) = await _start(
        handlers: {
          'GetCascadeTrajectorySteps': (_) async => {
            'steps': [
              for (var i = 0; i < 5; i++)
                _cmdStep(status: 'CORTEX_STEP_STATUS_DONE'),
              _cmdStep(
                status: 'CORTEX_STEP_STATUS_WAITING',
                requestedInteraction: _reqA,
              ),
            ],
          },
        },
      );
      await _waitUntil(() => _mainStep(ctrl, 5)?.waitingForInteraction == true);
      expect(ctrl.inAppNotice, isNull);

      await ctrl.respondToInteraction(
        cascadeId: 'cid-1',
        stepIndex: 5,
        interactionPayload: {
          'runCommand': {'confirm': true},
        },
      );
      expect(ctrl.isInteractionAnswered('cid-1', 5), isTrue);

      backend.emitAgentState(
        'cid-1',
        _cmdStep(
          status: 'CORTEX_STEP_STATUS_WAITING',
          requestedInteraction: _reqA,
          stdout: 'updated',
        ),
      );
      await _waitUntil(() => _mainStep(ctrl, 5)?.codeOrOutput == 'updated');

      expect(ctrl.activeRunStatus, isNot(contains('WAITING')));
      expect(ctrl.inAppNotice, isNull);
    },
  );
}
