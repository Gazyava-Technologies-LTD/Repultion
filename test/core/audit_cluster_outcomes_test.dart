import 'dart:async';

import 'package:agy_client/core/account_harness.dart';
import 'package:agy_client/core/agy_ffi.dart' show kLanguageServerService;
import 'package:agy_client/core/models.dart';
import 'package:flutter_test/flutter_test.dart';

class _StreamHandle {
  _StreamHandle({
    required this.profileId,
    required this.cascadeId,
    required this.onMessage,
    this.onClose,
  });

  final String profileId;
  final String cascadeId;
  final void Function(Map<String, dynamic> payload) onMessage;
  final void Function(String? error)? onClose;

  void emitStatus(
    String status, {
    List<int>? indices,
    List<Map<String, dynamic>>? steps,
  }) {
    final mainUpdate = <String, dynamic>{'status': status};
    if (indices != null && steps != null) {
      mainUpdate['stepsUpdate'] = {'indices': indices, 'steps': steps};
    }
    onMessage({
      'update': {
        'conversationId': cascadeId,
        'mainTrajectoryUpdate': mainUpdate,
      },
    });
  }
}

class _FakeClusterHost implements ClusterHost {
  _FakeClusterHost({required this.accounts, this.onSendMessage});

  @override
  final List<AccountProfile> accounts;

  final void Function(
    String profileId,
    String cascadeId,
    String prompt,
    _StreamHandle stream,
    int attempt,
  )? onSendMessage;

  final Map<String, _StreamHandle> streamsByCascade = {};
  final Map<String, int> attemptsByProfile = {};
  final List<({String profileId, String method, Map<String, dynamic> body})>
      rpcLog = [];
  final Map<String, List<Map<String, dynamic>>> pollStepsByCascade = {};
  final Map<String, String> pollStatusByCascade = {};
  final Completer<void> _noopCompleter = Completer<void>()..complete();
  int _cascadeSeq = 0;

  void Function(String profileId, String cascadeId, Completer<Map<String, dynamic>>)?
      onStartCascade;
  Future<Map<String, dynamic>> Function(String profileId)?
      onGetAllCascadeTrajectories;

  @override
  AccountProfile get activeAccount => accounts.first;

  @override
  List<FileDiffItem> get activeDiffs => const [];

  @override
  List<WorkspaceEntry> get dirEntries => const [];

  @override
  String get effectivePermissionPreset =>
      'AGENT_PERMISSION_PRESET_REQUEST_REVIEW';

  @override
  bool isQuotaProbeWorker(String profileId) => false;

  @override
  void logDiag(String level, String tag, String message) {}

  @override
  String? get logFilePath => null;

  @override
  String? get openedFileUri => null;

  @override
  String get plannerMode => 'default';

  @override
  Future<Map<String, dynamic>> poolRpc(
    String profileId,
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    rpcLog.add((profileId: profileId, method: method, body: body));
    switch (method) {
      case 'GetAuthStatus':
        return {
          'authStatus': {'hasValidAuth': true},
        };
      case 'RetrieveUserQuotaSummary':
        return {
          'groups': [
            {
              'displayName': 'Gemini',
              'buckets': [
                {'window': '5h', 'remainingFraction': 0.9},
              ],
            },
          ],
        };
      case 'StartCascade':
        final cid = 'cid_${profileId}_${++_cascadeSeq}';
        final handler = onStartCascade;
        if (handler != null) {
          final gate = Completer<Map<String, dynamic>>();
          handler(profileId, cid, gate);
          return gate.future;
        }
        return {'cascadeId': cid, 'trajectoryId': 'traj_$cid'};
      case 'SendUserCascadeMessage':
        final cid = body['cascadeId']?.toString() ?? '';
        final items = body['items'] as List<dynamic>? ?? const [];
        final prompt = items.isNotEmpty && items.first is Map
            ? (items.first as Map)['text']?.toString() ?? ''
            : '';
        final stream = streamsByCascade[cid];
        final attempt = (attemptsByProfile[profileId] ?? 0) + 1;
        attemptsByProfile[profileId] = attempt;
        if (stream != null && onSendMessage != null) {
          scheduleMicrotask(
            () => onSendMessage!(profileId, cid, prompt, stream, attempt),
          );
        }
        return const {};
      case 'GetCascadeTrajectorySteps':
        final cid = body['cascadeId']?.toString() ?? '';
        final result = <String, dynamic>{
          'steps': pollStepsByCascade[cid] ?? const [],
        };
        final st = pollStatusByCascade[cid];
        if (st != null) result['status'] = st;
        return result;
      case 'GetAllCascadeTrajectories':
        final handler = onGetAllCascadeTrajectories;
        if (handler != null) return handler(profileId);
        return const {'trajectorySummaries': <String, dynamic>{}};
      case 'CancelCascadeInvocation':
        return const {};
      default:
        return const {};
    }
  }

  @override
  void Function() pinPoolRoute(String profileId) => () {};

  @override
  ServerStatus poolWorkerStatusFor(String profileId) =>
      const ServerStatus(state: 'running', port: 9100, pid: 1234);

  @override
  Map<String, ServerStatus> get poolWorkerStatuses => {
        for (final acc in accounts) acc.id: poolWorkerStatusFor(acc.id),
      };

  @override
  Future<Map<String, dynamic>> readPreflightQuota(String id) =>
      poolRpc(id, 'RetrieveUserQuotaSummary');

  @override
  Future<void> refreshActiveDiffs() => _noopCompleter.future;

  @override
  List<ModelOption> get models => const [];

  @override
  ModelOption? get selectedModelOption => null;

  @override
  ClientSettings get settings => ClientSettings(
        activeAccountId: accounts.first.id,
        accounts: accounts,
      );

  @override
  void startPoolStream(
    String streamId,
    String profileId,
    String service,
    String method,
    Map<String, dynamic> body,
    void Function(Map<String, dynamic> payload) onMessage, {
    void Function(String? error)? onClose,
  }) {
    final cid = body['conversationId']?.toString() ?? '';
    streamsByCascade[cid] = _StreamHandle(
      profileId: profileId,
      cascadeId: cid,
      onMessage: onMessage,
      onClose: onClose,
    );
  }

  @override
  ServerStatus startPoolWorker(String profileId) =>
      poolWorkerStatusFor(profileId);

  @override
  void stopAllPoolWorkers() {}

  @override
  void stopPoolStream(String streamId) {}

  @override
  void stopPoolWorker(String profileId) {}

  @override
  VcsState get vcsState => const VcsState();
}

const _twoAccounts = [
  AccountProfile(id: 'a', appDataDir: 'a', label: 'Node A', email: 'a@test'),
  AccountProfile(id: 'b', appDataDir: 'b', label: 'Node B', email: 'b@test'),
];

const _oneAccount = [
  AccountProfile(id: 'a', appDataDir: 'a', label: 'Node A', email: 'a@test'),
];

void main() {
  test('error step before idle fails the slice and triggers failover', () async {
    final host = _FakeClusterHost(
      accounts: _twoAccounts,
      onSendMessage: (profileId, cid, prompt, stream, attempt) {
        if (profileId == 'a' && attempt == 1) {
          stream.emitStatus('CASCADE_RUN_STATUS_RUNNING');
          stream.emitStatus(
            'CASCADE_RUN_STATUS_IDLE',
            indices: [0, 1],
            steps: [
              {
                'status': 'CORTEX_STEP_STATUS_DONE',
                'plannerResponse': {'response': 'partial output'},
              },
              {
                'status': 'CORTEX_STEP_STATUS_ERROR',
                'errorMessage': 'quota exceeded',
              },
            ],
          );
          return;
        }
        stream.emitStatus(
          'CASCADE_RUN_STATUS_IDLE',
          indices: [0],
          steps: [
            {
              'status': 'CORTEX_STEP_STATUS_DONE',
              'plannerResponse': {'response': 'ok from $profileId'},
            },
          ],
        );
      },
    );
    final harness = AccountHarnessOrchestrator(host);
    addTearDown(harness.dispose);
    harness.setMode(HarnessMode.broadcast);
    harness.setAutoSleepMinutes(0);

    final seenA = <(HarnessNodeRunStatus, String?)>[];
    harness.addListener(() {
      final sliceA = harness.slices.where((s) => s.profileId == 'a').firstOrNull;
      if (sliceA != null) {
        final entry = (sliceA.status, sliceA.error);
        if (seenA.isEmpty || seenA.last != entry) seenA.add(entry);
      }
    });

    await harness.startRun('check error step');

    expect(
      seenA.any(
        (e) =>
            e.$1 == HarnessNodeRunStatus.failed &&
            (e.$2?.contains('quota exceeded') ?? false),
      ),
      isTrue,
      reason: 'Observed transitions for slice a: $seenA',
    );
    final sliceA = harness.slices.firstWhere((s) => s.profileId == 'a');
    expect(sliceA.reassignedFrom, isNotNull);
    expect(sliceA.executedByProfileId, 'b');
    expect(sliceA.status, HarnessNodeRunStatus.completed);
    expect(sliceA.outputText, 'ok from b');
  });

  test('error step before a later plannerResponse does not fail the slice', () async {
    final host = _FakeClusterHost(
      accounts: _oneAccount,
      onSendMessage: (profileId, cid, prompt, stream, attempt) {
        stream.emitStatus('CASCADE_RUN_STATUS_RUNNING');
        stream.emitStatus(
          'CASCADE_RUN_STATUS_IDLE',
          indices: [0, 1],
          steps: [
            {
              'status': 'CORTEX_STEP_STATUS_ERROR',
              'errorMessage': 'transient tool error',
            },
            {
              'status': 'CORTEX_STEP_STATUS_DONE',
              'plannerResponse': {'response': 'recovered answer'},
            },
          ],
        );
      },
    );
    final harness = AccountHarnessOrchestrator(host);
    addTearDown(harness.dispose);
    harness.setMode(HarnessMode.broadcast);
    harness.setAutoSleepMinutes(0);

    await harness.startRun('recover after tool error');

    final sliceA = harness.slices.single;
    expect(sliceA.status, HarnessNodeRunStatus.completed);
    expect(sliceA.outputText, 'recovered answer');
  });

  test('empty output at idle fails the slice', () async {
    final host = _FakeClusterHost(
      accounts: _oneAccount,
      onSendMessage: (profileId, cid, prompt, stream, attempt) {
        stream.emitStatus('CASCADE_RUN_STATUS_RUNNING');
        stream.emitStatus(
          'CASCADE_RUN_STATUS_IDLE',
          indices: [0],
          steps: [
            {
              'status': 'CORTEX_STEP_STATUS_DONE',
              'runCommand': {'commandLine': 'echo hi'},
            },
          ],
        );
      },
    );
    final harness = AccountHarnessOrchestrator(host);
    addTearDown(harness.dispose);
    harness.setMode(HarnessMode.broadcast);
    harness.setAutoSleepMinutes(0);

    await harness.startRun('do work without answer');

    final sliceA = harness.slices.single;
    expect(sliceA.status, HarnessNodeRunStatus.failed);
    expect(sliceA.error, contains('Worker finished without output'));
    expect(harness.outcome, HarnessRunOutcome.failed);
  });

  test('timed out slice is failover eligible and retryable', () async {
    final host = _FakeClusterHost(
      accounts: _twoAccounts,
      onSendMessage: (profileId, cid, prompt, stream, attempt) {
        if (profileId == 'a' && attempt == 1) {
          stream.emitStatus('CASCADE_RUN_STATUS_RUNNING');
          stream.emitStatus('CASCADE_RUN_STATUS_TIMED_OUT');
          return;
        }
        stream.emitStatus(
          'CASCADE_RUN_STATUS_IDLE',
          indices: [0],
          steps: [
            {
              'status': 'CORTEX_STEP_STATUS_DONE',
              'plannerResponse': {'response': 'ok from $profileId'},
            },
          ],
        );
      },
    );
    final harness = AccountHarnessOrchestrator(host);
    addTearDown(harness.dispose);
    harness.setMode(HarnessMode.broadcast);
    harness.setAutoSleepMinutes(0);

    final seenA = <HarnessNodeRunStatus>[];
    harness.addListener(() {
      final sliceA = harness.slices.where((s) => s.profileId == 'a').firstOrNull;
      if (sliceA != null && (seenA.isEmpty || seenA.last != sliceA.status)) {
        seenA.add(sliceA.status);
      }
    });

    await harness.startRun('timeout failover');

    expect(seenA, contains(HarnessNodeRunStatus.timedOut));
    final sliceA = harness.slices.firstWhere((s) => s.profileId == 'a');
    expect(sliceA.reassignedFrom, isNotNull);
    expect(sliceA.executedByProfileId, 'b');
    expect(sliceA.status, HarnessNodeRunStatus.completed);

    // Also verify retry works on a timed out slice without failover.
    final singleHost = _FakeClusterHost(
      accounts: _oneAccount,
      onSendMessage: (profileId, cid, prompt, stream, attempt) {
        if (attempt == 1) {
          stream.emitStatus('CASCADE_RUN_STATUS_TIMED_OUT');
          return;
        }
        stream.emitStatus(
          'CASCADE_RUN_STATUS_IDLE',
          indices: [0],
          steps: [
            {
              'status': 'CORTEX_STEP_STATUS_DONE',
              'plannerResponse': {'response': 'retried ok'},
            },
          ],
        );
      },
    );
    final singleHarness = AccountHarnessOrchestrator(singleHost);
    addTearDown(singleHarness.dispose);
    singleHarness.setMode(HarnessMode.broadcast);
    singleHarness.setAutoSleepMinutes(0);

    await singleHarness.startRun('retry after timeout');
    expect(singleHarness.slices.single.status, HarnessNodeRunStatus.timedOut);

    await singleHarness.retryNode('a');
    expect(singleHarness.slices.single.status, HarnessNodeRunStatus.completed);
    expect(singleHarness.slices.single.outputText, 'retried ok');
  });

  testWidgets(
    'inactivity timeout resets on step updates and pauses while waiting for interaction',
    (tester) async {
      late _StreamHandle activeStream;
      final started = Completer<void>();
      final host = _FakeClusterHost(
        accounts: _oneAccount,
        onSendMessage: (profileId, cid, prompt, stream, attempt) {
          activeStream = stream;
          stream.emitStatus('CASCADE_RUN_STATUS_RUNNING');
          if (!started.isCompleted) started.complete();
        },
      );
      final harness = AccountHarnessOrchestrator(
        host,
        turnInactivityTimeout: const Duration(seconds: 10),
      );
      addTearDown(harness.dispose);
      harness.setMode(HarnessMode.broadcast);
      harness.setAutoSleepMinutes(0);

      final runFuture = harness.startRun('slow active task');
      await tester.pump();
      expect(started.isCompleted, isTrue);

      // Step update before the 10s limit resets the inactivity timer.
      await tester.pump(const Duration(seconds: 6));
      expect(harness.slices.single.status, HarnessNodeRunStatus.running);
      activeStream.emitStatus(
        'CASCADE_RUN_STATUS_RUNNING',
        indices: [0],
        steps: [
          {
            'status': 'CORTEX_STEP_STATUS_RUNNING',
            'runCommand': {'commandLine': 'step 1'},
          },
        ],
      );
      await tester.pump(const Duration(seconds: 6));
      expect(harness.slices.single.status, HarnessNodeRunStatus.running);

      // Time spent in WAITING must not count toward inactivity timeout.
      activeStream.emitStatus(
        'CASCADE_RUN_STATUS_WAITING',
        indices: [0],
        steps: [
          {
            'status': 'CORTEX_STEP_STATUS_WAITING',
            'runCommand': {'commandLine': 'rm -rf temp'},
          },
        ],
      );
      await tester.pump(const Duration(seconds: 30));
      expect(harness.slices.single.status, HarnessNodeRunStatus.waiting);

      // Resuming from WAITING restarts the full inactivity window.
      host.pollStepsByCascade[activeStream.cascadeId] = [
        {
          'status': 'CORTEX_STEP_STATUS_DONE',
          'runCommand': {'commandLine': 'step 1'},
        },
      ];
      activeStream.emitStatus(
        'CASCADE_RUN_STATUS_RUNNING',
        indices: [0],
        steps: [
          {
            'status': 'CORTEX_STEP_STATUS_DONE',
            'runCommand': {'commandLine': 'step 1'},
          },
        ],
      );
      await tester.pump(const Duration(seconds: 6));
      expect(harness.slices.single.status, HarnessNodeRunStatus.running);

      // Reaching 10s without step changes (even with unchanged poll responses) times out.
      await tester.pump(const Duration(seconds: 5));
      await runFuture;

      expect(harness.slices.single.status, HarnessNodeRunStatus.timedOut);
      expect(
        host.rpcLog.any((e) => e.method == 'CancelCascadeInvocation'),
        isTrue,
      );
    },
  );

  testWidgets(
    'pollTimer preserves waiting state when stream enters WAITING during GetAllCascadeTrajectories',
    (tester) async {
      late _StreamHandle activeStream;
      final started = Completer<void>();
      final trajectoriesStarted = Completer<void>();
      final trajectoriesGate = Completer<Map<String, dynamic>>();
      final host = _FakeClusterHost(
        accounts: _oneAccount,
        onSendMessage: (profileId, cid, prompt, stream, attempt) {
          activeStream = stream;
          stream.emitStatus('CASCADE_RUN_STATUS_RUNNING');
          if (!started.isCompleted) started.complete();
        },
      );
      host.onGetAllCascadeTrajectories = (_) {
        if (!trajectoriesStarted.isCompleted) trajectoriesStarted.complete();
        return trajectoriesGate.future;
      };
      final harness = AccountHarnessOrchestrator(
        host,
        turnInactivityTimeout: const Duration(seconds: 2),
      );
      addTearDown(harness.dispose);
      harness.setMode(HarnessMode.broadcast);
      harness.setAutoSleepMinutes(0);

      final runFuture = harness.startRun('poll race test');
      await tester.pump();
      expect(started.isCompleted, isTrue);

      // Keep the turn active until the 3s poll tick fires.
      await tester.pump(const Duration(seconds: 1));
      activeStream.emitStatus(
        'CASCADE_RUN_STATUS_RUNNING',
        indices: [0],
        steps: [
          {
            'status': 'CORTEX_STEP_STATUS_RUNNING',
            'runCommand': {'commandLine': 'preparing'},
          },
        ],
      );
      await tester.pump(const Duration(seconds: 1));
      activeStream.emitStatus(
        'CASCADE_RUN_STATUS_RUNNING',
        indices: [0],
        steps: [
          {
            'status': 'CORTEX_STEP_STATUS_DONE',
            'runCommand': {'commandLine': 'preparing'},
          },
        ],
      );

      // Advance to the 3s poll tick; GetAllCascadeTrajectories stays pending.
      await tester.pump(const Duration(seconds: 1));
      expect(trajectoriesStarted.isCompleted, isTrue);

      // Stream enters WAITING while GetAllCascadeTrajectories is in flight.
      activeStream.emitStatus(
        'CASCADE_RUN_STATUS_WAITING',
        indices: [1],
        steps: [
          {
            'status': 'CORTEX_STEP_STATUS_WAITING',
            'runCommand': {'commandLine': 'echo approve'},
          },
        ],
      );
      await tester.pump();
      expect(harness.slices.single.status, HarnessNodeRunStatus.waiting);

      // Stale RUNNING summary arrives after the stream already entered WAITING.
      trajectoriesGate.complete({
        'trajectorySummaries': {
          activeStream.cascadeId: {'status': 'CASCADE_RUN_STATUS_RUNNING'},
        },
      });
      await tester.pump();
      await tester.pump();

      // Must stay paused in WAITING past the 2s inactivity window (before next 3s poll tick).
      await tester.pump(const Duration(milliseconds: 2500));
      await tester.pump();
      expect(harness.slices.single.status, HarnessNodeRunStatus.waiting);

      activeStream.emitStatus(
        'CASCADE_RUN_STATUS_IDLE',
        indices: [1, 2],
        steps: [
          {
            'status': 'CORTEX_STEP_STATUS_DONE',
            'runCommand': {'commandLine': 'echo approve'},
          },
          {
            'status': 'CORTEX_STEP_STATUS_DONE',
            'plannerResponse': {'response': 'done after waiting'},
          },
        ],
      );
      await runFuture;
      expect(harness.slices.single.status, HarnessNodeRunStatus.completed);
    },
  );

  testWidgets(
    'identical step update in stream does not reset inactivity timeout',
    (tester) async {
      late _StreamHandle activeStream;
      final started = Completer<void>();
      final host = _FakeClusterHost(
        accounts: _oneAccount,
        onSendMessage: (profileId, cid, prompt, stream, attempt) {
          activeStream = stream;
          stream.emitStatus('CASCADE_RUN_STATUS_RUNNING');
          if (!started.isCompleted) started.complete();
        },
      );
      final harness = AccountHarnessOrchestrator(
        host,
        turnInactivityTimeout: const Duration(seconds: 10),
      );
      addTearDown(harness.dispose);
      harness.setMode(HarnessMode.broadcast);
      harness.setAutoSleepMinutes(0);

      final runFuture = harness.startRun('duplicate step update');
      await tester.pump();
      expect(started.isCompleted, isTrue);

      final step = {
        'status': 'CORTEX_STEP_STATUS_RUNNING',
        'runCommand': {'commandLine': 'step 1'},
      };
      activeStream.emitStatus(
        'CASCADE_RUN_STATUS_RUNNING',
        indices: [0],
        steps: [step],
      );
      await tester.pump(const Duration(seconds: 6));
      expect(harness.slices.single.status, HarnessNodeRunStatus.running);

      // Re-emitting the exact same step must not reset the inactivity window.
      activeStream.emitStatus(
        'CASCADE_RUN_STATUS_RUNNING',
        indices: [0],
        steps: [Map<String, dynamic>.from(step)],
      );
      await tester.pump(const Duration(seconds: 5));
      await tester.pump();

      expect(harness.slices.single.status, HarnessNodeRunStatus.timedOut);
      await runFuture;
    },
  );

  testWidgets(
    'status-only WAITING followed by non-terminal IDLE clears waiting state and resumes timeout',
    (tester) async {
      late _StreamHandle activeStream;
      final started = Completer<void>();
      final host = _FakeClusterHost(
        accounts: _oneAccount,
        onSendMessage: (profileId, cid, prompt, stream, attempt) {
          activeStream = stream;
          stream.emitStatus('CASCADE_RUN_STATUS_WAITING');
          if (!started.isCompleted) started.complete();
        },
      );
      final harness = AccountHarnessOrchestrator(
        host,
        turnInactivityTimeout: const Duration(seconds: 2),
      );
      addTearDown(harness.dispose);
      harness.setMode(HarnessMode.broadcast);
      harness.setAutoSleepMinutes(0);

      final runFuture = harness.startRun('status-only waiting');
      await tester.pump();
      expect(started.isCompleted, isTrue);
      expect(harness.slices.single.status, HarnessNodeRunStatus.waiting);

      // Past the 2s inactivity timeout, still paused in WAITING (before 3s poll tick).
      await tester.pump(const Duration(milliseconds: 2500));
      expect(harness.slices.single.status, HarnessNodeRunStatus.waiting);

      // IDLE without observedRunningOrResponse/output/error does not finish the turn.
      activeStream.emitStatus('CASCADE_RUN_STATUS_IDLE');
      await tester.pump();
      expect(harness.slices.single.status, HarnessNodeRunStatus.running);

      // Inactivity timer restarted on leaving WAITING and fires after 2s.
      await tester.pump(const Duration(milliseconds: 2500));
      await tester.pump();
      expect(harness.slices.single.status, HarnessNodeRunStatus.timedOut);
      await runFuture;
    },
  );

  test('uuid containing 429 is not failover eligible', () {
    expect(
      isFailoverEligibleError(StateError('Cascade 1a429b ended with ERROR')),
      isFalse,
    );
    expect(
      isFailoverEligibleError(StateError('Cascade 123429 ended with ERROR')),
      isFalse,
    );
    expect(
      isFailoverEligibleError(StateError('Cascade 429 ended with ERROR')),
      isFalse,
    );
    expect(
      isFailoverEligibleError(
        StateError('dial tcp 127.0.0.1:50321: connection refused'),
      ),
      isFalse,
    );
    expect(
      isFailoverEligibleError(
        StateError('Error for 550e8400-0429-41d4-a716-446655440000'),
      ),
      isFalse,
    );
    expect(
      isFailoverEligibleError(StateError('HTTP 429'), cascadeId: '429'),
      isTrue,
    );
    expect(
      isFailoverEligibleError(
        StateError('Cascade failed: foo-429'),
        cascadeId: 'foo-429',
      ),
      isFalse,
    );
    expect(
      isFailoverEligibleError(
        StateError('Cascade failed: FOO-429'),
        cascadeId: 'foo-429',
      ),
      isFalse,
    );
    expect(
      isFailoverEligibleError(
        StateError('foo-429: HTTP 429'),
        cascadeId: 'foo-429',
      ),
      isTrue,
    );
    expect(
      isFailoverEligibleError(
        StateError('Error CID_429_503_UPPER'),
        cascadeId: 'cid_429_503_upper',
      ),
      isFalse,
    );
    expect(
      isFailoverEligibleError(
        StateError('Error cid_503_long'),
        cascadeId: 'CID_503_LONG',
      ),
      isFalse,
    );
    expect(isFailoverEligibleError(StateError('HTTP 429')), isTrue);
    expect(isFailoverEligibleError(StateError('HTTP 503')), isTrue);
    expect(
      isFailoverEligibleError(StateError('Cascade 429 ended with 429')),
      isTrue,
    );
    expect(isFailoverEligibleError(StateError('RESOURCE_EXHAUSTED')), isTrue);
    expect(isFailoverEligibleError(StateError('UNAVAILABLE')), isTrue);
    expect(isFailoverEligibleError(StateError('quota exceeded')), isTrue);
    expect(
      isFailoverEligibleError(StateError('Cascade 1a429b timed out')),
      isTrue,
    );
    expect(isFailoverEligibleError(TimeoutException('wait')), isTrue);
  });

  test('retry clears finishedAt so elapsed is never negative', () async {
    const baseSlice = HarnessSlice(
      profileId: 'a',
      accountLabel: 'Node A',
      title: 'Task',
      prompt: 'Prompt',
      cascadeId: 'old_cid',
      worktreeDiffStat: '1 file changed',
    );
    final now = DateTime.now();
    final finishedSlice = baseSlice.copyWith(
      startedAt: now,
      finishedAt: now.subtract(const Duration(seconds: 5)),
    );
    expect(finishedSlice.elapsed, Duration.zero);

    final cleared = finishedSlice.copyWith(
      clearFinishedAt: true,
      clearCascadeId: true,
      clearWorktreeDiffStat: true,
    );
    expect(cleared.finishedAt, isNull);
    expect(cleared.cascadeId, isNull);
    expect(cleared.worktreeDiffStat, isNull);

    Completer<Map<String, dynamic>>? secondStartGate;
    final host = _FakeClusterHost(
      accounts: _oneAccount,
      onSendMessage: (profileId, cid, prompt, stream, attempt) {
        if (attempt == 1) {
          stream.emitStatus('CASCADE_RUN_STATUS_ERROR');
          return;
        }
        stream.emitStatus(
          'CASCADE_RUN_STATUS_IDLE',
          indices: [0],
          steps: [
            {
              'status': 'CORTEX_STEP_STATUS_DONE',
              'plannerResponse': {'response': 'retry succeeded'},
            },
          ],
        );
      },
    );
    final harness = AccountHarnessOrchestrator(host);
    addTearDown(harness.dispose);
    harness.setMode(HarnessMode.broadcast);
    harness.setAutoSleepMinutes(0);

    await harness.startRun('first attempt fails');
    final failedSlice = harness.slices.single;
    expect(failedSlice.status, HarnessNodeRunStatus.failed);
    expect(failedSlice.cascadeId, isNotNull);
    expect(failedSlice.finishedAt, isNotNull);

    // Seed a stale worktreeDiffStat to confirm _runNodeSlice clears it on retry.
    harness.loadHistoryRun(
      HarnessRunRecord(
        id: 'stale-run',
        timestamp: DateTime.now(),
        mode: HarnessMode.broadcast,
        workspaceMode: HarnessWorkspaceMode.readOnly,
        prompt: 'first attempt fails',
        phase: HarnessPhase.error,
        outcome: HarnessRunOutcome.failed,
        slices: [
          failedSlice.copyWith(worktreeDiffStat: 'stale.dart | 2 +-'),
        ],
      ),
    );

    final startedSecond = Completer<void>();
    host.onStartCascade = (profileId, cid, gate) {
      secondStartGate = gate;
      if (!startedSecond.isCompleted) startedSecond.complete();
    };

    final retryFuture = harness.retryNode('a');
    await startedSecond.future;

    final runningSlice = harness.slices.single;
    expect(runningSlice.status, HarnessNodeRunStatus.running);
    expect(runningSlice.finishedAt, isNull);
    expect(runningSlice.cascadeId, isNull);
    expect(runningSlice.worktreeDiffStat, isNull);
    expect(runningSlice.elapsed, isNotNull);
    expect(runningSlice.elapsed!.isNegative, isFalse);

    secondStartGate!.complete({'cascadeId': 'cid_a_retry'});
    await retryFuture;

    final doneSlice = harness.slices.single;
    expect(doneSlice.status, HarnessNodeRunStatus.completed);
    expect(doneSlice.cascadeId, 'cid_a_retry');
    expect(doneSlice.finishedAt, isNotNull);
    expect(doneSlice.worktreeDiffStat, isNull);
    expect(doneSlice.elapsed!.isNegative, isFalse);
  });
}
