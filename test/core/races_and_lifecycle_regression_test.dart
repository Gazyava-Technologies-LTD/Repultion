import 'dart:async';

import 'package:agy_client/core/account_harness.dart';
import 'package:agy_client/core/diag_reporter.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/main.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

const _settings = ClientSettings(
  autoStartServer: false,
  activeWorkspaceUri: 'file:///cluster-repo',
  accounts: [
    AccountProfile(id: 'default', appDataDir: 'antigravity'),
    AccountProfile(
      id: 'second',
      appDataDir: 'antigravity',
      email: 'second@example.test',
      isolated: true,
    ),
    AccountProfile(
      id: 'worker',
      appDataDir: 'antigravity',
      email: 'worker@example.test',
      isolated: true,
    ),
  ],
);

typedef _GitResult = ({int exitCode, String stdout, String stderr});
const _gitOk = (exitCode: 0, stdout: '', stderr: '');
const _gitRoot = (exitCode: 0, stdout: '/cluster-repo', stderr: '');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final failRoot in [true, false]) {
    test(
      'worktree ${failRoot ? 'rev-parse' : 'add'} failure prevents dispatch',
      () async {
        final backend = _RaceBackend();
        final controller = createHermeticController(backend: backend);
        addTearDown(controller.dispose);
        await controller.initialize();
        final harness = AccountHarnessOrchestrator(
          controller,
          gitRunner: (args) async => args.contains('rev-parse') && !failRoot
              ? _gitRoot
              : !failRoot && args.contains('status')
              ? _gitOk
              : !failRoot && args.contains('symbolic-ref')
              ? (exitCode: 0, stdout: 'main\n', stderr: '')
              : (exitCode: 128, stdout: '', stderr: 'repository unavailable'),
        );
        addTearDown(harness.dispose);
        harness.setMode(HarnessMode.broadcast);
        harness.setWorkspaceMode(HarnessWorkspaceMode.gitWorktree);
        harness.setAutoSleepMinutes(0);
        await harness.startRun('Use isolated worktrees');
        expect(harness.outcome, HarnessRunOutcome.failed);
        expect(
          harness.slices,
          everyElement(
            predicate<HarnessSlice>(
              (slice) =>
                  slice.status == HarnessNodeRunStatus.failed &&
                  slice.error!.contains('repository unavailable'),
            ),
          ),
        );
        expect(
          backend.calls.where((call) => call.method == 'StartCascade'),
          isEmpty,
        );
        expect(backend.sends, isEmpty);
      },
    );
  }

  test(
    'late worktree cleanup keeps the new run intact and retries failed removal',
    () async {
      final controller = createHermeticController(backend: _RaceBackend());
      addTearDown(controller.dispose);
      await controller.initialize();
      final removing = Completer<void>();
      final removal = Completer<_GitResult>();
      final paths = <String>[];
      final harness = AccountHarnessOrchestrator(
        controller,
        gitRunner: (args) async {
          if (args.contains('rev-parse')) return _gitRoot;
          if (args.contains('worktree') && args.contains('remove')) {
            paths.add(args.last);
            if (paths.length == 1) {
              removing.complete();
              return removal.future;
            }
          }
          return _gitOk;
        },
      );
      addTearDown(harness.dispose);
      harness.setMode(HarnessMode.broadcast);
      harness.setWorkspaceMode(HarnessWorkspaceMode.gitWorktree);
      harness.setAutoSleepMinutes(0);
      harness.toggleProfileSelected('second');
      harness.toggleProfileSelected('worker');
      await harness.startRun('First run');
      final first = harness.slices.single.worktreePath!;
      final cleanup = harness.cleanupWorktrees();
      await removing.future;
      await harness.startRun('Second run');
      final second = harness.slices.single.worktreePath!;
      expect(second, isNot(first));
      removal.complete((exitCode: 1, stdout: '', stderr: 'worktree locked'));
      await cleanup;
      expect(harness.slices.single.worktreePath, second);
      expect(paths, [first]);
      await harness.cleanupWorktrees();
      expect(paths, unorderedEquals([first, first, second]));
      expect(harness.hasActiveWorktrees, isFalse);
    },
  );

  test(
    'cancellation targets the pool profile that owns the coordinator',
    () async {
      final backend = _RaceBackend()..holdDecomposition = true;
      final controller = createHermeticController(backend: backend);
      addTearDown(controller.dispose);
      await controller.initialize();
      final harness = controller.harness;
      harness.toggleProfileSelected('default');
      harness.setAutoSleepMinutes(0);
      final run = harness.startRun('Decompose this request');
      final cascadeId = await backend.decomposing.future;
      await harness.cancelRun();
      await run;
      final cancels = backend.calls
          .where((call) => call.method == 'CancelCascadeInvocation')
          .toList();
      expect(cancels, isNotEmpty);
      for (final cancel in cancels) {
        expect(cancel.profile, 'second');
        expect(cancel.body['cascadeId'], cascadeId);
      }
      expect(harness.outcome, HarnessRunOutcome.cancelled);
    },
  );

  test(
    'a terminal synthesis coordinator failure with output is partial, not success',
    () async {
      final backend = _RaceBackend()..failSynthesis = true;
      final controller = createHermeticController(backend: backend);
      addTearDown(controller.dispose);
      await controller.initialize();
      controller.harness.setMode(HarnessMode.broadcast);
      controller.harness.setAutoSleepMinutes(0);
      await controller.harness.startRun('Collect and synthesize results');
      expect(controller.harness.outcome, HarnessRunOutcome.partial);
      expect(controller.harness.outcome, isNot(HarnessRunOutcome.success));
      expect(controller.harness.phase, HarnessPhase.completed);
      expect(
        controller.harness.runError,
        contains('CASCADE_RUN_STATUS_FAILED'),
      );
      expect(controller.harness.synthesizedOutput, contains('Worker response'));
    },
  );

  test('a poll in flight across a primary switch delivers surviving worker replies', () async {
    final backend = _RaceBackend();
    final controller = createHermeticController(backend: backend);
    addTearDown(controller.dispose);
    await controller.initialize();
    controller.startPoolWorker('worker');
    final reply = controller.poolRpc('worker', 'Held');
    final oldPrimary = controller.rpc('Held');
    final oldPrimaryRejected = expectLater(oldPrimary, throwsStateError);
    final pollStarted = backend.holdNextPoll();
    backend.reply(backend.calls.last.requestId, data: {'old': true});
    final workerCall = backend.calls.singleWhere(
      (call) => call.profile == 'worker' && call.method == 'Held',
    );
    backend.reply(workerCall.requestId, data: {'survived': true});
    final resumePoll = await pollStarted;
    await controller.switchAccount('second');
    await oldPrimaryRejected;
    resumePoll();
    expect(await reply, {'survived': true});
    await controller.removeAccount('worker');
    expect(backend.stoppedWorkers, ['worker']);
    expect(controller.poolWorkerStatusFor('worker').isRunning, isFalse);
  });

  testWidgets('drafts and queued messages are isolated across A to B to A', (
    tester,
  ) async {
    final backend = _RaceBackend();
    final controller = _TestRaceController(backend);
    try {
      await controller.initialize();
      await tester.pump();
      final selected = controller.selectConversation('same-chat');
      await tester.pump();
      await selected;
      backend.agentState('same-chat', idle: false);
      await tester.pump();
      await controller.sendMessage('queued on A');
      controller.setDraftText('same-chat', 'draft on A');
      controller.setDraftText(null, 'new draft on A');
      expect(controller.queuedMessages.single.text, 'queued on A');

      await controller.switchAccount('second');
      await tester.pump();
      await pumpWidgetUntil(tester, () => controller.serverStatus.isRunning);
      backend.agentState('same-chat', idle: true);
      await tester.pump();
      expect(backend.sends, isEmpty);
      expect(controller.getDraftText('same-chat'), isEmpty);
      controller.setDraftText('same-chat', 'draft on B');
      expect(controller.queuedMessages, isEmpty);

      await controller.switchAccount('default');
      await tester.pump();
      await pumpWidgetUntil(tester, () => controller.serverStatus.isRunning);
      final reselected = controller.selectConversation('same-chat');
      await tester.pump();
      await reselected;
      expect(controller.getDraftText('same-chat'), 'draft on A');
      expect(controller.getDraftText(null), 'new draft on A');
      expect(controller.queuedMessages.single.text, 'queued on A');
      backend.agentState('same-chat', idle: true);
      await tester.pump();
      expect(backend.sends.single.profile, 'default');
      expect(controller.queuedMessages, isEmpty);
    } finally {
      controller.dispose();
    }
  });

  testWidgets(
    'both primary and pool RPC deadlines cancel the native requests',
    (tester) async {
      final backend = _RaceBackend();
      final controller = createHermeticController(backend: backend);
      try {
        await controller.initialize();
        await tester.pump();
        controller.startPoolWorker('worker');
        const deadline = Duration(milliseconds: 5);
        final primary = controller.rpc('Held', const {}, 'service', deadline);
        final worker = controller.poolRpc(
          'worker',
          'Held',
          const {},
          'service',
          deadline,
        );
        final primaryTimedOut = expectLater(
          primary,
          throwsA(isA<TimeoutException>()),
        );
        final workerTimedOut = expectLater(
          worker,
          throwsA(isA<TimeoutException>()),
        );
        final ids = backend.calls
            .where((call) => call.method == 'Held')
            .map((call) => call.requestId);
        await tester.pump(deadline);
        await primaryTimedOut;
        await workerTimedOut;
        expect(backend.cancelledRequests, containsAll(ids));
      } finally {
        controller.dispose();
      }
    },
  );

  testWidgets('retry reconciles a timed-out chat send that lands late', (
    tester,
  ) async {
    final backend = _RaceBackend()..holdChatSend = true;
    final controller = createHermeticController(backend: backend);
    try {
      await controller.initialize();
      await tester.pump();
      final selected = controller.selectConversation('chat');
      await tester.pump();
      await selected;
      final sent = controller.sendMessage('possible duplicate');
      await tester.pump(const Duration(seconds: 60));
      await sent;
      expect(controller.queuedMessages.single.error, contains('timed out'));
      expect(
        backend.cancelledRequests,
        contains(backend.sends.single.requestId),
      );
      backend.chatSteps = [
        {
          'userInput': {'query': 'possible duplicate'},
        },
      ];
      controller.retryQueuedMessage(controller.queuedMessages.single);
      await tester.pump();
      expect(backend.sends, hasLength(1));
      expect(controller.queuedMessages, isEmpty);
    } finally {
      controller.dispose();
    }
  });

  testWidgets(
    'disposal removes the tray method handler and disables setInTray',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      final controller = _TestRaceController(_RaceBackend());
      var disposed = false;
      try {
        await controller.initialize();
        const channel = MethodChannel('agy_client/tray');
        final message = channel.codec.encodeMethodCall(
          const MethodCall('onTrayStateChanged', true),
        );
        final messenger = tester.binding.defaultBinaryMessenger;
        expect(
          await messenger.handlePlatformMessage(channel.name, message, null),
          isNotNull,
        );
        expect(controller.isInTray, isTrue);
        disposed = true;
        controller.dispose();
        controller.setInTray(false);
        expect(controller.isInTray, isTrue);
        expect(
          await messenger.handlePlatformMessage(channel.name, message, null),
          isNull,
        );
      } finally {
        if (!disposed) controller.dispose();
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  testWidgets(
    'tray channel syncs theme mode changes and forwards onOpenWorkspace',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      const channel = MethodChannel('agy_client/tray');
      final sentThemes = <Object?>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'setThemeMode') {
          sentThemes.add(call.arguments);
        }
        return null;
      });

      final controller = _TestRaceController(_RaceBackend());
      try {
        await controller.initialize();
        await controller.setTrayThemeMode('DARK');
        await controller.setTrayThemeMode('dark');
        await controller.setTrayThemeMode('light');
        await controller.setTrayThemeMode('unknown');
        await controller.setTrayThemeMode('system');
        expect(sentThemes, ['dark', 'light', 'system']);

        final openMsg = channel.codec.encodeMethodCall(
          const MethodCall('onOpenWorkspace', 'file:///second-instance-repo'),
        );
        final blankMsg = channel.codec.encodeMethodCall(
          const MethodCall('onOpenWorkspace', '   '),
        );
        await messenger.handlePlatformMessage(channel.name, blankMsg, null);
        await messenger.handlePlatformMessage(channel.name, openMsg, null);
        expect(controller.openedWorkspaces, ['file:///second-instance-repo']);

        sentThemes.clear();
        await tester.pumpWidget(AgyClientApp(controller: controller));
        await tester.pump();
        controller.updateClientSettings(
          controller.settings.copyWith(themeMode: 'dark'),
        );
        await tester.pump();
        controller.updateClientSettings(
          controller.settings.copyWith(themeMode: 'light'),
        );
        await tester.pump();
        expect(sentThemes, ['dark', 'light']);
      } finally {
        messenger.setMockMethodCallHandler(channel, null);
        await tester.pumpWidget(const SizedBox.shrink());
        controller.dispose();
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  testWidgets('disposing during worker startup stops the async continuation', (
    tester,
  ) async {
    final backend = _RaceBackend()..workerStarting = true;
    final controller = createHermeticController(backend: backend);
    await controller.initialize();
    final poweringOn = controller.harness.powerOnNode('worker');
    final startsBeforeDispose = backend.startedWorkers.length;
    final stopsBeforeDispose = backend.stoppedWorkers.length;
    final callsBeforeDispose = backend.calls.length;
    controller.dispose();
    await tester.pump(const Duration(milliseconds: 150));
    await poweringOn;
    expect(backend.startedWorkers, hasLength(startsBeforeDispose));
    expect(backend.stoppedWorkers, hasLength(stopsBeforeDispose));
    expect(backend.calls, hasLength(callsBeforeDispose));
  });

  test(
    'early diagnostic errors flush and disposing unregisters the exact sink',
    () async {
      registerDiagLogSink(null);
      reportCaughtError('RACE_EARLY', 'before initialize');
      final backend = _RaceBackend();
      final controller = createHermeticController(backend: backend);
      addTearDown(controller.dispose);
      await controller.initialize();
      expect(
        backend.diagnostics,
        contains(('RACE_EARLY', 'before initialize')),
      );
      controller.dispose();

      reportCaughtError('RACE_AFTER_DISPOSE', 'after dispose');
      expect(
        backend.diagnostics,
        isNot(contains(('RACE_AFTER_DISPOSE', 'after dispose'))),
      );
      final received = <(String, String)>[];
      void sink(String _, String tag, String message) =>
          received.add((tag, message));
      registerDiagLogSink(sink);
      addTearDown(() => unregisterDiagLogSink(sink));
      expect(received, contains(('RACE_AFTER_DISPOSE', 'after dispose')));
      expect(received, isNot(contains(('RACE_EARLY', 'before initialize'))));
    },
  );

  test('stage and unstage preserve server stderr through structured and bool results', () async {
    final controller = createHermeticController(backend: _RaceBackend());
    addTearDown(controller.dispose);
    await controller.initialize();
    expect(await controller.gitStageResult('file.dart'), (
      ok: false,
      output: 'index.lock exists',
    ));
    expect(await controller.gitUnstage('file.dart'), isFalse);
    expect(controller.lastError, 'path is not staged');
  });
}

typedef _Call = ({
  String requestId,
  String profile,
  String method,
  Map<String, dynamic> body,
});

class _TestRaceController extends HermeticTestController {
  _TestRaceController(_RaceBackend backend) : super(backend: backend);

  final openedWorkspaces = <String>[];

  @override
  Future<void> refreshWslDistros() async {}

  @override
  Future<void> openWorkspace(String pathOrUri) async {
    openedWorkspaces.add(pathOrUri);
  }
}

class _RaceBackend extends FakeNativeBackend {
  _RaceBackend()
    : super(
        initialSettings: _settings,
        nativeLoaded: false,
        supportsEventWakeup: true,
        serverState: 'running',
      );

  String _primary = 'default';
  int _nextCascade = 0;
  final _streams = <String, String>{};
  final calls = <_Call>[];
  Iterable<_Call> get sends =>
      calls.where((call) => call.method == 'SendUserCascadeMessage');
  final startedWorkers = <String>[];
  final stoppedWorkers = <String>[];
  final cancelledRequests = <String>[];
  final diagnostics = <(String, String)>[];
  final decomposing = Completer<String>();
  Completer<void Function()>? _nextPoll;
  bool holdDecomposition = false;
  bool failSynthesis = false;
  bool holdChatSend = false;
  bool workerStarting = false;
  List<Map<String, dynamic>> chatSteps = [];

  Future<void Function()> holdNextPoll() =>
      (_nextPoll = Completer<void Function()>()).future;

  @override
  Future<List<CoreEvent>> pollEventsAsync() {
    final events = pollEvents();
    final held = _nextPoll;
    _nextPoll = null;
    if (held == null) return Future.value(events);
    final result = Completer<List<CoreEvent>>();
    held.complete(() => result.complete(events));
    return result.future;
  }

  @override
  void startServerAsync({
    String? binaryPath,
    String? appDataDir,
    String? profileId,
    bool isolated = false,
  }) {
    _primary = profileId!;
    super.startServerAsync(
      binaryPath: binaryPath,
      appDataDir: appDataDir,
      profileId: profileId,
      isolated: isolated,
    );
  }

  @override
  ServerStatus poolStartWorkerAsync({
    required String profileId,
    String? binaryPath,
    String? appDataDir,
    bool isolated = true,
  }) {
    startedWorkers.add(profileId);
    return workerStarting
        ? const ServerStatus(state: 'starting')
        : const ServerStatus(state: 'running', port: 5555, pid: 555);
  }

  @override
  ServerStatus poolStopWorker(String profileId) {
    stoppedWorkers.add(profileId);
    return const ServerStatus();
  }

  @override
  bool cancelRpc(String requestId) {
    cancelledRequests.add(requestId);
    return true;
  }

  @override
  void logDiag(String level, String tag, String message) {
    diagnostics.add((tag, message));
  }

  @override
  void startStream(
    String streamId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    if (streamId.startsWith('harness_')) {
      _streams[body['conversationId'] as String] = streamId;
    }
  }

  @override
  void poolStartStream(
    String streamId,
    String profileId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    startStream(streamId, service, method, body);
  }

  void reply(
    String requestId, {
    Map<String, dynamic> data = const {},
    String? error,
  }) {
    enqueueEvent(
      CoreEvent(
        type: 'rpcResult',
        raw: {
          'requestId': requestId,
          'ok': error == null,
          'data': data,
          'error': ?error,
        },
      ),
    );
  }

  void agentState(String id, {required bool idle}) {
    enqueueEvent(
      CoreEvent(
        type: 'streamMessage',
        raw: {
          'streamId': 'agent_state',
          'payload': {
            'update': {
              'conversationId': id,
              'status': idle
                  ? 'CASCADE_RUN_STATUS_IDLE'
                  : 'CASCADE_RUN_STATUS_RUNNING',
              'fullyIdle': idle,
            },
          },
        },
      ),
    );
  }

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    poolRpcAsync(requestId, _primary, service, method, body);
  }

  @override
  void poolRpcAsync(
    String requestId,
    String profileId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    calls.add((
      requestId: requestId,
      profile: profileId,
      method: method,
      body: body,
    ));
    switch (method) {
      case 'Held':
        return;
      case 'StartCascade':
        reply(requestId, data: {'cascadeId': 'cluster-${++_nextCascade}'});
      case 'GitStage':
        reply(requestId, data: {'exitCode': 1, 'stderr': 'index.lock exists'});
      case 'GitUnstage':
        reply(requestId, error: 'path is not staged');
      case 'GetCascadeTrajectorySteps':
        reply(requestId, data: {'steps': chatSteps});
      case 'SendUserCascadeMessage':
        final id = body['cascadeId'] as String;
        final streamId = _streams[id];
        if (streamId == null && holdChatSend) return;
        reply(requestId);
        if (streamId == null) return;
        final text = ((body['items'] as List).first as Map)['text'] as String;
        if (holdDecomposition && text.contains('Split the following')) {
          decomposing.complete(id);
          return;
        }
        final failed = failSynthesis && text.contains('Synthesize them');
        enqueueEvent(
          CoreEvent(
            type: 'streamMessage',
            raw: {
              'streamId': streamId,
              'payload': {
                'update': {
                  'mainTrajectoryUpdate': {
                    'status': failed
                        ? 'CASCADE_RUN_STATUS_FAILED'
                        : 'CASCADE_RUN_STATUS_IDLE',
                    'stepsUpdate': {
                      'indices': [0],
                      'steps': [
                        {
                          'plannerResponse': {'response': 'Worker response'},
                        },
                      ],
                    },
                  },
                },
              },
            },
          ),
        );
      default:
        reply(requestId);
    }
  }
}
