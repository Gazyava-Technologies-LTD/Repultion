import 'dart:async';

import 'package:agy_client/core/account_harness.dart';
import 'package:agy_client/core/chat/interaction_decision.dart';
import 'package:agy_client/core/diag_reporter.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/chat/message_actions.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/account_harness_panel.dart';
import 'package:agy_client/ui/widgets/chat_step_card.dart';
import 'package:agy_client/ui/widgets/split_chat_pane.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

ChatStep _step({
  required int index,
  required ChatStepKind kind,
  required Map<String, dynamic>? requested,
  String? rawType,
  String title = 'Step',
  String text = '',
  bool waitingForInteraction = true,
}) => ChatStep(
  index: index,
  kind: kind,
  rawType: rawType ?? 'CORTEX_STEP_TYPE_${kind.name.toUpperCase()}',
  status: waitingForInteraction
      ? 'CORTEX_STEP_STATUS_WAITING'
      : 'CORTEX_STEP_STATUS_DONE',
  title: title,
  text: text,
  waitingForInteraction: waitingForInteraction,
  requestedInteraction: requested,
);

ThemeData _theme() => buildAgyTheme(
  brightness: Brightness.light,
  seedColor: const Color(kAgyDefaultSeedArgb),
);

class _RecordingBackend extends FakeNativeBackend {
  _RecordingBackend({ClientSettings? settings})
    : super(
        nativeLoaded: false,
        serverState: 'running',
        supportsEventWakeup: true,
        initialSettings:
            settings ?? const ClientSettings(autoStartServer: false),
      );

  final List<({String profileId, String method, Map<String, dynamic> body})>
  rpcLog = [];
  final Map<String, ServerStatus> workers = {};
  final Map<String, String> streamByCascade = {};
  final Map<String, Map<String, dynamic>> waitingStepByProfile = {};
  final Map<String, int> _waitingIndexByCascade = {};
  final List<Completer<void>> pendingInteractionGates = [];
  bool holdInteractions = false;
  int _cascadeSeq = 0;

  @override
  ServerStatus poolStartWorkerAsync({
    required String profileId,
    String? binaryPath,
    String? appDataDir,
    bool isolated = true,
  }) {
    final st = ServerStatus(
      state: 'running',
      port: 9100 + workers.length + 1,
      pid: 6100 + workers.length + 1,
    );
    workers[profileId] = st;
    enqueueEvent(
      CoreEvent(
        type: 'poolWorkerStatus',
        raw: {
          'type': 'poolWorkerStatus',
          'profileId': profileId,
          'status': {'state': st.state, 'port': st.port, 'pid': st.pid},
        },
      ),
    );
    return st;
  }

  @override
  ServerStatus poolStopWorker(String profileId) {
    workers.remove(profileId);
    return const ServerStatus(state: 'stopped');
  }

  @override
  void poolStopAll() => workers.clear();

  @override
  Map<String, ServerStatus> poolStatuses() => Map.unmodifiable(workers);

  void emitSplitStep(String cascadeId, Map<String, dynamic> step) {
    enqueueEvent(
      CoreEvent(
        type: 'streamMessage',
        raw: {
          'type': 'streamMessage',
          'streamId': 'agent_state_split',
          'payload': {
            'update': {
              'conversationId': cascadeId,
              'mainTrajectoryUpdate': {
                'stepsUpdate': {
                  'indices': [step['index'] ?? 3],
                  'steps': [step],
                },
              },
            },
          },
        },
      ),
    );
  }

  void _emitWaiting(String streamId, String cid, Map<String, dynamic> step) {
    final idx = (step['index'] as int?) ?? 0;
    _waitingIndexByCascade[cid] = idx;
    enqueueEvent(
      CoreEvent(
        type: 'streamMessage',
        raw: {
          'type': 'streamMessage',
          'streamId': streamId,
          'payload': {
            'update': {
              'conversationId': cid,
              'mainTrajectoryUpdate': {
                'status': 'CASCADE_RUN_STATUS_WAITING',
                'stepsUpdate': {
                  'indices': [idx],
                  'steps': [step],
                },
              },
            },
          },
        },
      ),
    );
  }

  void _emitDone(
    String streamId,
    String cid,
    String text, {
    int? resolvedWaitingIndex,
  }) {
    final indices = <int>[
      ?resolvedWaitingIndex,
      resolvedWaitingIndex == 1 ? 2 : 1,
    ];
    final steps = <Map<String, dynamic>>[
      if (resolvedWaitingIndex != null)
        {'status': 'CORTEX_STEP_STATUS_DONE'},
      {
        'status': 'CORTEX_STEP_STATUS_DONE',
        'plannerResponse': {'response': text},
      },
    ];
    enqueueEvent(
      CoreEvent(
        type: 'streamMessage',
        raw: {
          'type': 'streamMessage',
          'streamId': streamId,
          'payload': {
            'update': {
              'conversationId': cid,
              'mainTrajectoryUpdate': {
                'status': 'CASCADE_RUN_STATUS_IDLE',
                'stepsUpdate': {'indices': indices, 'steps': steps},
              },
            },
          },
        },
      ),
    );
  }

  void _handleRpc(
    String requestId,
    String profileId,
    String method,
    Map<String, dynamic> body,
  ) {
    rpcLog.add((profileId: profileId, method: method, body: body));
    Map<String, dynamic> data = const {};
    if (method == 'GetAuthStatus') {
      data = {
        'authStatus': {'hasValidAuth': true},
      };
    } else if (method == 'RetrieveUserQuotaSummary') {
      data = {
        'groups': [
          {
            'displayName': 'group-a',
            'buckets': [
              {'window': '5h', 'remainingFraction': 0.9},
            ],
          },
        ],
      };
    } else if (method == 'StartCascade') {
      final cid = 'cid_${profileId}_${++_cascadeSeq}';
      data = {'cascadeId': cid, 'trajectoryId': 'traj_$cid'};
    } else if (method == 'GetCascadeTrajectory') {
      final cid = body['cascadeId']?.toString() ?? '';
      data = {
        'trajectory': {'trajectoryId': 'traj_$cid'},
      };
    } else if (method == 'SendUserCascadeMessage') {
      final cid = body['cascadeId']?.toString() ?? '';
      final items = body['items'] as List<dynamic>? ?? const [];
      final text = items.isNotEmpty && items.first is Map
          ? (items.first as Map)['text']?.toString() ?? ''
          : '';
      final isMetaPrompt =
          text.contains('Split the following') ||
          text.contains('Synthesize them');
      final streamId = streamByCascade[cid];
      final waitStep = isMetaPrompt ? null : waitingStepByProfile[profileId];
      if (streamId != null) {
        if (waitStep != null) {
          _emitWaiting(streamId, cid, waitStep);
        } else if (text.contains('Split the following')) {
          _emitDone(
            streamId,
            cid,
            '[{"title":"Part 1","prompt":"Handle part 1"},{"title":"Part 2","prompt":"Handle part 2"}]',
          );
        } else {
          _emitDone(streamId, cid, 'Done on $profileId');
        }
      }
    } else if (method == 'HandleCascadeUserInteraction') {
      final cid = body['cascadeId']?.toString() ?? '';
      final streamId = streamByCascade[cid];
      final resolvedIdx = _waitingIndexByCascade.remove(cid);
      if (holdInteractions) {
        final gate = Completer<void>();
        pendingInteractionGates.add(gate);
        unawaited(
          gate.future.then((_) {
            if (streamId != null) {
              _emitDone(
                streamId,
                cid,
                'Resumed on $profileId',
                resolvedWaitingIndex: resolvedIdx,
              );
            }
            enqueueEvent(
              CoreEvent(
                type: 'rpcResult',
                raw: {
                  'type': 'rpcResult',
                  'requestId': requestId,
                  'ok': true,
                  'data': data,
                },
              ),
            );
          }),
        );
        return;
      }
      if (streamId != null) {
        _emitDone(
          streamId,
          cid,
          'Resumed on $profileId',
          resolvedWaitingIndex: resolvedIdx,
        );
      }
    }

    enqueueEvent(
      CoreEvent(
        type: 'rpcResult',
        raw: {
          'type': 'rpcResult',
          'requestId': requestId,
          'ok': true,
          'data': data,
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
    _handleRpc(requestId, 'primary', method, body);
  }

  @override
  void poolRpcAsync(
    String requestId,
    String profileId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    _handleRpc(requestId, profileId, method, body);
  }

  @override
  void startStream(
    String streamId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    final cid = body['conversationId']?.toString();
    if (cid != null) streamByCascade[cid] = streamId;
  }

  @override
  void poolStartStream(
    String streamId,
    String profileId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    final cid = body['conversationId']?.toString();
    if (cid != null) streamByCascade[cid] = streamId;
  }
}

ClientSettings _clusterSettings({
  String activeAccountId = 'default',
  List<AccountProfile>? accounts,
}) => ClientSettings(
  autoStartServer: false,
  activeAccountId: activeAccountId,
  accounts:
      accounts ??
      const [
        AccountProfile(
          id: 'default',
          appDataDir: 'antigravity',
          label: 'Primary',
          email: 'lead@example.com',
        ),
        AccountProfile(
          id: 'acc_2',
          appDataDir: 'antigravity-2',
          label: 'Worker 2',
          email: 'w2@example.com',
          isolated: true,
        ),
      ],
);

Future<void> _waitFor(
  WidgetTester tester,
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 10),
}) async {
  final sw = Stopwatch()..start();
  while (!predicate()) {
    if (sw.elapsed > timeout) {
      fail('Timed out waiting for condition after $timeout');
    }
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump(const Duration(milliseconds: 25));
  }
}

void main() {
  testWidgets(
    'decision key follows requestedInteraction, not step kind',
    (tester) async {
      final recorded = <(String, String, String)>[];
      void sink(String level, String tag, String msg) {
        recorded.add((level, tag, msg));
      }

      registerDiagLogSink(sink);
      addTearDown(() => unregisterDiagLogSink(sink));

      // Known keys derive strictly from requestedInteraction.keys.first.
      expect(
        interactionDecision(
          _step(
            index: 1,
            kind: ChatStepKind.notifyUser,
            requested: {'fileAccess': <String, dynamic>{}},
          ),
          allow: true,
        ),
        {
          'fileAccess': {'allow': true},
        },
      );
      expect(
        interactionDecision(
          _step(
            index: 1,
            kind: ChatStepKind.notifyUser,
            requested: {'fileAccess': <String, dynamic>{}},
          ),
          allow: false,
        ),
        {
          'fileAccess': {'allow': false},
        },
      );
      expect(
        interactionDecision(
          _step(
            index: 2,
            kind: ChatStepKind.runCommand,
            requested: {'runCommand': <String, dynamic>{}},
          ),
          allow: true,
        ),
        {
          'runCommand': {'confirm': true},
        },
      );
      expect(
        interactionDecision(
          _step(
            index: 2,
            kind: ChatStepKind.runCommand,
            requested: {'runCommand': <String, dynamic>{}},
          ),
          allow: false,
        ),
        {
          'runCommand': {'confirm': false},
        },
      );
      expect(
        interactionDecision(
          _step(
            index: 3,
            kind: ChatStepKind.runCommand,
            requested: {'browser': <String, dynamic>{}},
          ),
          allow: true,
        ),
        {
          'browser': {'allow': true},
        },
      );
      expect(
        interactionDecision(
          _step(
            index: 3,
            kind: ChatStepKind.runCommand,
            requested: {'browser': <String, dynamic>{}},
          ),
          allow: false,
        ),
        {
          'browser': {'allow': false},
        },
      );
      expect(
        interactionDecision(
          _step(
            index: 4,
            kind: ChatStepKind.codeAction,
            requested: {'permission': {'path': '/etc/hosts'}},
          ),
          allow: true,
        ),
        {
          'permission': {'allow': true, 'scope': 'PERMISSION_SCOPE_ONCE'},
        },
      );
      expect(
        interactionDecision(
          _step(
            index: 4,
            kind: ChatStepKind.codeAction,
            requested: {'permission': {'path': '/etc/hosts'}},
          ),
          allow: false,
        ),
        {
          'permission': {'allow': false},
        },
      );
      expect(
        interactionDecision(
          _step(
            index: 5,
            kind: ChatStepKind.mcpTool,
            requested: {'mcp': <String, dynamic>{}},
          ),
          allow: true,
        ),
        {
          'mcp': {'confirm': true},
        },
      );
      expect(
        interactionDecision(
          _step(
            index: 5,
            kind: ChatStepKind.mcpTool,
            requested: {'mcp': <String, dynamic>{}},
          ),
          allow: false,
        ),
        {
          'mcp': {'confirm': false},
        },
      );

      // askQuestion is a known key that requires form submission, not Allow/Deny.
      expect(
        interactionDecision(
          _step(
            index: 6,
            kind: ChatStepKind.notifyUser,
            requested: {'askQuestion': <String, dynamic>{}},
          ),
          allow: true,
        ),
        isNull,
      );
      expect(
        interactionDecision(
          _step(
            index: 6,
            kind: ChatStepKind.notifyUser,
            requested: {'askQuestion': <String, dynamic>{}},
          ),
          allow: false,
        ),
        isNull,
      );
      expect(
        isAskQuestionInteraction(
          _step(
            index: 7,
            kind: ChatStepKind.other,
            rawType: 'CORTEX_STEP_TYPE_ASK_QUESTION',
            requested: const {},
          ),
        ),
        isTrue,
      );
      expect(
        isAskQuestionInteraction(
          _step(
            index: 8,
            kind: ChatStepKind.runCommand,
            rawType: 'CORTEX_STEP_TYPE_ASK_QUESTION',
            requested: {'runCommand': <String, dynamic>{}},
          ),
        ),
        isFalse,
      );
      expect(recorded, isEmpty);

      // Unknown key, empty map, and null requestedInteraction return null and log.
      expect(
        interactionDecision(
          _step(
            index: 101,
            kind: ChatStepKind.codeAction,
            requested: {'unknownThing': <String, dynamic>{}},
          ),
          allow: true,
        ),
        isNull,
      );
      expect(
        interactionDecision(
          _step(
            index: 102,
            kind: ChatStepKind.runCommand,
            requested: const {},
          ),
          allow: true,
        ),
        isNull,
      );
      expect(
        interactionDecision(
          _step(
            index: 103,
            kind: ChatStepKind.runCommand,
            requested: null,
          ),
          allow: true,
        ),
        isNull,
      );
      expect(
        recorded.any((e) => e.$3.contains('unknownThing')),
        isTrue,
        reason: 'Expected diagnostic log for unknownThing, got: $recorded',
      );
      expect(
        recorded.where((e) => e.$3.toLowerCase().contains('empty')).length,
        greaterThanOrEqualTo(2),
        reason: 'Expected diagnostic logs for empty/null requests: $recorded',
      );

      // ChatStepCard hides Allow/Deny for unknown interaction types.
      final unknownStep = _step(
        index: 104,
        kind: ChatStepKind.codeAction,
        requested: {'unknownThing': <String, dynamic>{}},
        title: 'Unknown action',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: _theme(),
          home: Scaffold(
            body: ChatStepCard(
              step: unknownStep,
              showThinking: false,
              codeFontSize: 13,
              onApproveInteraction: () {},
              onRejectInteraction: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.widgetWithText(FilledButton, 'Allow'), findsNothing);
      expect(find.widgetWithText(TextButton, 'Deny'), findsNothing);
      expect(find.textContaining('Unsupported interaction'), findsOneWidget);

      // ChatStepCard shows Allow/Deny for fileAccess on notifyUser.
      final fileAccessStep = _step(
        index: 105,
        kind: ChatStepKind.notifyUser,
        requested: {'fileAccess': <String, dynamic>{}},
        title: 'Read file?',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: _theme(),
          home: Scaffold(
            body: ChatStepCard(
              step: fileAccessStep,
              showThinking: false,
              codeFontSize: 13,
              onApproveInteraction: () {},
              onRejectInteraction: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.widgetWithText(FilledButton, 'Allow'), findsOneWidget);
      expect(find.widgetWithText(TextButton, 'Deny'), findsOneWidget);

      // ChatStepCard hides Allow/Deny for askQuestion when no submit callback is given.
      final askOnlyStep = _step(
        index: 106,
        kind: ChatStepKind.other,
        rawType: 'CORTEX_STEP_TYPE_ASK_QUESTION',
        requested: {'askQuestion': <String, dynamic>{}},
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: _theme(),
          home: Scaffold(
            body: ChatStepCard(
              step: askOnlyStep,
              showThinking: false,
              codeFontSize: 13,
              onApproveInteraction: () {},
              onRejectInteraction: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.widgetWithText(FilledButton, 'Allow'), findsNothing);
      expect(find.widgetWithText(TextButton, 'Deny'), findsNothing);

      // handleInteraction and SplitChatPane use requestedInteraction.keys.first.
      final backend = _RecordingBackend();
      final ctrl = createHermeticController(backend: backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      handleInteraction(ctrl, fileAccessStep, allow: true, cascadeId: 'cid-m');
      handleInteraction(ctrl, unknownStep, allow: true, cascadeId: 'cid-m');
      await _waitFor(
        tester,
        () => backend.rpcLog.any(
          (e) => e.method == 'HandleCascadeUserInteraction',
        ),
      );
      final msgInteractions = backend.rpcLog
          .where((e) => e.method == 'HandleCascadeUserInteraction')
          .toList();
      expect(msgInteractions, hasLength(1));
      expect(
        (msgInteractions.single.body['interaction'] as Map)['fileAccess'],
        {'allow': true},
      );
      expect(
        (msgInteractions.single.body['interaction'] as Map).containsKey(
          'permission',
        ),
        isFalse,
      );

      backend.rpcLog.clear();
      await ctrl.openSplitConversation('split-1');
      backend.emitSplitStep('split-1', {
        'index': 7,
        'type': 'CORTEX_STEP_TYPE_NOTIFY_USER',
        'status': 'CORTEX_STEP_STATUS_WAITING',
        'notifyUser': {'message': 'Allow file access?'},
        'requestedInteraction': {'fileAccess': <String, dynamic>{}},
      });
      await tester.pumpWidget(
        MaterialApp(
          theme: _theme(),
          home: Scaffold(
            body: SizedBox(
              width: 420,
              height: 600,
              child: SplitChatPane(controller: ctrl, onOpenFile: (_) {}),
            ),
          ),
        ),
      );
      await _waitFor(
        tester,
        () => find.widgetWithText(FilledButton, 'Allow').evaluate().isNotEmpty,
      );
      await tester.tap(find.widgetWithText(FilledButton, 'Allow'));
      await _waitFor(
        tester,
        () => backend.rpcLog.any(
          (e) => e.method == 'HandleCascadeUserInteraction',
        ),
      );
      final splitInteraction =
          backend.rpcLog
                  .firstWhere((e) => e.method == 'HandleCascadeUserInteraction')
                  .body['interaction']
              as Map;
      expect(splitInteraction['fileAccess'], {'allow': true});
      expect(splitInteraction.containsKey('permission'), isFalse);
    },
  );

  testWidgets(
    'cluster slice uses the shared decision for askQuestion',
    (tester) async {
      final askPayload = {
        'index': 2,
        'type': 'CORTEX_STEP_TYPE_ASK_QUESTION',
        'status': 'CORTEX_STEP_STATUS_WAITING',
        'requestedInteraction': {
          'askQuestion': {
            'questions': [
              {
                'question': 'Deploy target?',
                'options': [
                  {'id': 'staging', 'text': 'Staging'},
                  {'id': 'prod', 'text': 'Production'},
                ],
              },
            ],
          },
        },
      };

      final backend = _RecordingBackend(settings: _clusterSettings());
      backend.waitingStepByProfile['acc_2'] = askPayload;
      final ctrl = createHermeticController(backend: backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      ctrl.harness.setWorkspaceMode(HarnessWorkspaceMode.sharedWorkspace);

      Future<void> awaitRun(Future<void> future) async {
        var done = false;
        unawaited(future.whenComplete(() => done = true));
        await _waitFor(tester, () => done);
      }

      final runFuture = ctrl.harness.startRun('Run cluster task');
      await _waitFor(
        tester,
        () =>
            ctrl.harness.slices
                .where((s) => s.profileId == 'acc_2')
                .firstOrNull
                ?.status ==
            HarnessNodeRunStatus.waiting,
      );

      // respondToNodeInteraction must NOT send {'permission': {'allow': true}} for askQuestion.
      await awaitRun(ctrl.harness.respondToNodeInteraction('acc_2', allow: true));
      expect(
        backend.rpcLog.where((e) => e.method == 'HandleCascadeUserInteraction'),
        isEmpty,
      );

      // Render panel for the waiting isolated worker.
      await tester.pumpWidget(
        MaterialApp(
          theme: _theme(),
          home: Scaffold(
            body: SizedBox(
              width: 380,
              height: 900,
              child: AccountHarnessPanel(controller: ctrl),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      await tester.scrollUntilVisible(
        find.text('Deploy target?'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pump();

      // Allow/Deny must be hidden; isolated worker must not show Open in chat / Split View.
      expect(find.widgetWithText(FilledButton, 'Allow'), findsNothing);
      expect(find.widgetWithText(TextButton, 'Deny'), findsNothing);
      expect(find.text('Open in chat'), findsNothing);
      expect(find.text('Deploy target?'), findsOneWidget);

      // Only primary slice (default) may show Split View button; isolated acc_2 must not.
      expect(
        find.byTooltip('Open worker in Split View'),
        findsOneWidget,
        reason: 'Only the primary worker slice should expose Split View',
      );

      // Answering askQuestion routes directly to acc_2 via poolRpc (never primary RPC).
      backend.rpcLog.clear();
      await tester.ensureVisible(find.text('Staging'));
      await tester.pump();
      await tester.tap(find.text('Staging'));
      await tester.pump();
      await tester.ensureVisible(find.widgetWithText(FilledButton, 'Submit'));
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, 'Submit'));
      await tester.pump();

      await _waitFor(
        tester,
        () => backend.rpcLog.any(
          (e) => e.method == 'HandleCascadeUserInteraction',
        ),
      );
      await awaitRun(runFuture);

      final sent = backend.rpcLog
          .where((e) => e.method == 'HandleCascadeUserInteraction')
          .toList();
      expect(sent, hasLength(1));
      expect(sent.single.profileId, 'acc_2');
      expect(sent.single.profileId, isNot('primary'));
      final interaction = sent.single.body['interaction'] as Map;
      expect(interaction.containsKey('permission'), isFalse);
      final askResp = interaction['askQuestion'] as Map;
      expect(askResp['cancelled'], isFalse);
      final responses = askResp['responses'] as List;
      expect((responses.single as Map)['selectedOptionIds'], ['staging']);

      // Unknown interaction type in cluster slice hides Allow/Deny and sends no RPC.
      backend.rpcLog.clear();
      backend.waitingStepByProfile['acc_2'] = {
        'index': 5,
        'type': 'CORTEX_STEP_TYPE_CODE_ACTION',
        'status': 'CORTEX_STEP_STATUS_WAITING',
        'requestedInteraction': {'unknownThing': <String, dynamic>{}},
      };
      final unknownRun = ctrl.harness.startRun('Run unknown interaction');
      await _waitFor(
        tester,
        () =>
            ctrl.harness.slices
                .where((s) => s.profileId == 'acc_2')
                .firstOrNull
                ?.status ==
            HarnessNodeRunStatus.waiting,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.widgetWithText(FilledButton, 'Allow'), findsNothing);
      expect(find.widgetWithText(TextButton, 'Deny'), findsNothing);
      expect(find.textContaining('Unsupported interaction'), findsOneWidget);
      await awaitRun(ctrl.harness.respondToNodeInteraction('acc_2', allow: true));
      await awaitRun(
        ctrl.harness.submitNodeAskQuestion('acc_2', const [], cancelled: false),
      );
      expect(
        backend.rpcLog.where((e) => e.method == 'HandleCascadeUserInteraction'),
        isEmpty,
      );
      await awaitRun(ctrl.harness.cancelRun());
      await awaitRun(unknownRun);

      // Mismatched expectedStepIndex refuses to answer a replaced askQuestion step.
      backend.rpcLog.clear();
      backend.waitingStepByProfile['acc_2'] = askPayload;
      final staleAskRun = ctrl.harness.startRun('Stale askQuestion');
      await _waitFor(
        tester,
        () =>
            ctrl.harness.slices
                .where((s) => s.profileId == 'acc_2')
                .firstOrNull
                ?.status ==
            HarnessNodeRunStatus.waiting,
      );
      await awaitRun(
        ctrl.harness.submitNodeAskQuestion(
          'acc_2',
          const [],
          cancelled: true,
          expectedStepIndex: 999,
        ),
      );
      expect(
        backend.rpcLog.where((e) => e.method == 'HandleCascadeUserInteraction'),
        isEmpty,
      );
      await awaitRun(ctrl.harness.cancelRun());
      await awaitRun(staleAskRun);

      // Known binary types use requestedInteraction.keys.first, not step.kind.
      for (final (rawType, bodyKey, bodyVal, reqKey, expectedKey, expectedField, allow) in [
        (
          'CORTEX_STEP_TYPE_RUN_COMMAND',
          'runCommand',
          {'commandLine': 'echo 1'},
          'runCommand',
          'runCommand',
          'confirm',
          true,
        ),
        (
          'CORTEX_STEP_TYPE_NOTIFY_USER',
          'notifyUser',
          {'message': 'Read?'},
          'fileAccess',
          'fileAccess',
          'allow',
          true,
        ),
        (
          'CORTEX_STEP_TYPE_RUN_COMMAND',
          'runCommand',
          {'commandLine': 'open'},
          'browser',
          'browser',
          'allow',
          false,
        ),
        (
          'CORTEX_STEP_TYPE_CODE_ACTION',
          'codeAction',
          {'actionSpec': <String, dynamic>{}},
          'permission',
          'permission',
          'allow',
          true,
        ),
        (
          'CORTEX_STEP_TYPE_MCP_TOOL',
          'mcpTool',
          {'toolName': 'read'},
          'mcp',
          'mcp',
          'confirm',
          false,
        ),
      ]) {
        backend.rpcLog.clear();
        backend.waitingStepByProfile['acc_2'] = {
          'index': 9,
          'type': rawType,
          'status': 'CORTEX_STEP_STATUS_WAITING',
          bodyKey: bodyVal,
          'requestedInteraction': {reqKey: <String, dynamic>{}},
        };
        final f = ctrl.harness.startRun('Verify $reqKey');
        await _waitFor(
          tester,
          () =>
              ctrl.harness.slices
                  .where((s) => s.profileId == 'acc_2')
                  .firstOrNull
                  ?.status ==
              HarnessNodeRunStatus.waiting,
        );
        await awaitRun(ctrl.harness.respondToNodeInteraction('acc_2', allow: allow));
        await awaitRun(f);
        final call = backend.rpcLog.firstWhere(
          (e) => e.method == 'HandleCascadeUserInteraction',
        );
        expect(call.profileId, 'acc_2');
        final payload = call.body['interaction'] as Map;
        expect(payload[expectedKey], {
          expectedField: allow,
          if (expectedKey == 'permission' && allow)
            'scope': 'PERMISSION_SCOPE_ONCE',
        });
      }

      // Primary worker askQuestion may expose Open in chat without Allow/Deny.
      backend.rpcLog.clear();
      backend.waitingStepByProfile.clear();
      backend.waitingStepByProfile['primary'] = askPayload;
      final primaryRun = ctrl.harness.startRun('Primary askQuestion');
      await _waitFor(
        tester,
        () =>
            ctrl.harness.slices
                .where((s) => s.profileId == 'default')
                .firstOrNull
                ?.status ==
            HarnessNodeRunStatus.waiting,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.widgetWithText(FilledButton, 'Allow'), findsNothing);
      expect(find.widgetWithText(TextButton, 'Deny'), findsNothing);
      expect(find.text('Open in chat'), findsOneWidget);
      await awaitRun(ctrl.harness.cancelRun());
      await awaitRun(primaryRun);
    },
  );

  testWidgets(
    'build does not emit diagnostics for empty or unknown requestedInteraction',
    (tester) async {
      final recorded = <(String, String, String)>[];
      void sink(String level, String tag, String msg) {
        recorded.add((level, tag, msg));
      }

      registerDiagLogSink(sink);
      addTearDown(() => unregisterDiagLogSink(sink));

      final unknownCardStep = _step(
        index: 201,
        kind: ChatStepKind.codeAction,
        requested: {'unknownWidgetBuild': <String, dynamic>{}},
        title: 'Unknown build card',
      );
      final emptyCardStep = _step(
        index: 202,
        kind: ChatStepKind.runCommand,
        requested: const {},
        title: 'Empty build card',
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: _theme(),
          home: Scaffold(
            body: Column(
              children: [
                ChatStepCard(
                  step: unknownCardStep,
                  showThinking: false,
                  codeFontSize: 13,
                  onApproveInteraction: () {},
                  onRejectInteraction: () {},
                ),
                ChatStepCard(
                  step: emptyCardStep,
                  showThinking: false,
                  codeFontSize: 13,
                  onApproveInteraction: () {},
                  onRejectInteraction: () {},
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pumpWidget(
        MaterialApp(
          theme: _theme(),
          home: Scaffold(
            body: Column(
              children: [
                ChatStepCard(
                  step: unknownCardStep,
                  showThinking: false,
                  codeFontSize: 14,
                  onApproveInteraction: () {},
                  onRejectInteraction: () {},
                ),
                ChatStepCard(
                  step: emptyCardStep,
                  showThinking: false,
                  codeFontSize: 14,
                  onApproveInteraction: () {},
                  onRejectInteraction: () {},
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      expect(
        recorded,
        isEmpty,
        reason: 'ChatStepCard.build must not emit diagnostics: $recorded',
      );

      // Same invariant for AccountHarnessPanel slice card.
      final backend = _RecordingBackend(settings: _clusterSettings());
      backend.waitingStepByProfile['acc_2'] = {
        'index': 203,
        'type': 'CORTEX_STEP_TYPE_CODE_ACTION',
        'status': 'CORTEX_STEP_STATUS_WAITING',
        'requestedInteraction': {'unknownClusterBuild': <String, dynamic>{}},
      };
      final ctrl = createHermeticController(backend: backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      ctrl.harness.setWorkspaceMode(HarnessWorkspaceMode.sharedWorkspace);

      Future<void> awaitRun(Future<void> future) async {
        var done = false;
        unawaited(future.whenComplete(() => done = true));
        await _waitFor(tester, () => done);
      }

      final run = ctrl.harness.startRun('Unknown build cluster');
      await _waitFor(
        tester,
        () =>
            ctrl.harness.slices
                .where((s) => s.profileId == 'acc_2')
                .firstOrNull
                ?.status ==
            HarnessNodeRunStatus.waiting,
      );
      recorded.clear();
      await tester.pumpWidget(
        MaterialApp(
          theme: _theme(),
          home: Scaffold(
            body: SizedBox(
              width: 380,
              height: 900,
              child: AccountHarnessPanel(controller: ctrl),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.widgetWithText(FilledButton, 'Allow'), findsNothing);
      expect(find.widgetWithText(TextButton, 'Deny'), findsNothing);
      expect(
        recorded,
        isEmpty,
        reason: 'AccountHarnessPanel.build must not emit diagnostics: $recorded',
      );
      await awaitRun(ctrl.harness.cancelRun());
      await awaitRun(run);
    },
  );

  testWidgets(
    'stale node interaction completion from cancelled run does not unlock newer run',
    (tester) async {
      final backend = _RecordingBackend(settings: _clusterSettings());
      backend.holdInteractions = true;
      backend.waitingStepByProfile['acc_2'] = {
        'index': 4,
        'type': 'CORTEX_STEP_TYPE_RUN_COMMAND',
        'status': 'CORTEX_STEP_STATUS_WAITING',
        'runCommand': {'commandLine': 'echo 1'},
        'requestedInteraction': {'runCommand': <String, dynamic>{}},
      };
      final ctrl = createHermeticController(backend: backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      ctrl.harness.setWorkspaceMode(HarnessWorkspaceMode.sharedWorkspace);

      Future<void> awaitRun(Future<void> future) async {
        var done = false;
        unawaited(future.whenComplete(() => done = true));
        await _waitFor(tester, () => done);
      }

      // Start run 1 and send an interaction that stays held on gate 1.
      final run1 = ctrl.harness.startRun('Run 1');
      await _waitFor(
        tester,
        () =>
            ctrl.harness.slices
                .where((s) => s.profileId == 'acc_2')
                .firstOrNull
                ?.status ==
            HarnessNodeRunStatus.waiting,
      );
      final resp1 = ctrl.harness.respondToNodeInteraction('acc_2', allow: true);
      await _waitFor(tester, () => backend.pendingInteractionGates.length == 1);
      expect(ctrl.harness.isNodeInteractionPending('acc_2'), isTrue);

      // Cancel run 1 and start run 2 for the same profile.
      await awaitRun(ctrl.harness.cancelRun());
      await awaitRun(run1);

      final run2 = ctrl.harness.startRun('Run 2');
      await _waitFor(
        tester,
        () =>
            ctrl.harness.slices
                .where((s) => s.profileId == 'acc_2')
                .firstOrNull
                ?.status ==
            HarnessNodeRunStatus.waiting,
      );
      final resp2 = ctrl.harness.respondToNodeInteraction('acc_2', allow: true);
      await _waitFor(tester, () => backend.pendingInteractionGates.length == 2);
      expect(ctrl.harness.isNodeInteractionPending('acc_2'), isTrue);

      // Completing stale run 1 must not unlock run 2.
      backend.pendingInteractionGates[0].complete();
      await awaitRun(resp1);
      expect(
        ctrl.harness.isNodeInteractionPending('acc_2'),
        isTrue,
        reason: 'Stale run 1 completion cleared run 2 pending interaction lock',
      );

      // Duplicate click during run 2 must still be rejected while gate 2 is held.
      await awaitRun(ctrl.harness.respondToNodeInteraction('acc_2', allow: false));
      expect(backend.pendingInteractionGates, hasLength(2));

      // Completing run 2 clears the lock and finishes run 2.
      backend.pendingInteractionGates[1].complete();
      await awaitRun(resp2);
      await awaitRun(run2);
      expect(ctrl.harness.isNodeInteractionPending('acc_2'), isFalse);
    },
  );
}
