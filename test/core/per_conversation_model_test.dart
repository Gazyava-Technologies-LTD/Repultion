import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/session.dart';
import 'package:agy_client/ui/pages/chat/input.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/split_chat_pane.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

const _neonJson = <String, dynamic>{
  'label': 'Gemini 4 Neon (High)',
  'modelId': 'MODEL_NEON_HIGH',
  'modelOrAlias': {'model': 'MODEL_NEON_HIGH'},
  'isRecommended': true,
};

const _heliumJson = <String, dynamic>{
  'label': 'Gemini 4 Helium (Low)',
  'modelId': 'MODEL_HELIUM_LOW',
  'modelOrAlias': {'model': 'MODEL_HELIUM_LOW'},
};

const _opusJson = <String, dynamic>{
  'label': 'Claude Opus 4.5',
  'modelId': 'MODEL_CLAUDE_OPUS',
  'modelOrAlias': {'model': 'MODEL_CLAUDE_OPUS'},
};

class _ModelBackend extends FakeNativeBackend {
  _ModelBackend()
    : super(
        serverState: 'running',
        nativeLoaded: false,
        supportsEventWakeup: true,
      );

  final Map<String, List<Map<String, dynamic>>> stepsByCascade = {};
  final Map<String, List<Map<String, dynamic>>> genMetadataByCascade = {};
  List<Map<String, dynamic>> remoteOverrideModels = const [];
  final List<({String method, Map<String, dynamic> body})> calls = [];
  int _nextCreatedId = 1;
  bool forkParentHistoryOnStart = false;

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    calls.add((method: method, body: body));
    Map<String, dynamic> data = const {};
    switch (method) {
      case 'GetAuthStatus':
        data = {
          'authResult': {'hasValidAuth': true},
        };
      case 'GetUserStatus':
        data = {
          'userStatus': {
            'email': 'dev@example.com',
            'cascadeModelConfigData': {
              'clientModelConfigs': [_neonJson, _heliumJson, _opusJson],
            },
            if (remoteOverrideModels.isNotEmpty)
              'remoteCascadeModelConfigOverride': {
                'clientModelConfigs': remoteOverrideModels,
              },
          },
        };
      case 'GetCascadeModelConfigData':
        data = {
          'clientModelConfigs': [_neonJson, _heliumJson, _opusJson],
        };
      case 'GetAllCascadeTrajectories':
        data = {
          'trajectorySummaries': {
            for (final id in stepsByCascade.keys)
              id: {
                'cascadeId': id,
                'summary': 'Chat $id',
                'stepCount': stepsByCascade[id]!.length,
                'status': 'CASCADE_RUN_STATUS_IDLE',
              },
          },
        };
      case 'GetCascadeTrajectorySteps':
        final cid = body['cascadeId']?.toString() ?? '';
        data = {'steps': stepsByCascade[cid] ?? const []};
      case 'GetCascadeTrajectoryGeneratorMetadata':
        final cid = body['cascadeId']?.toString() ?? '';
        data = {'generatorMetadata': genMetadataByCascade[cid] ?? const []};
      case 'StartCascade':
        final id = 'created-${_nextCreatedId++}';
        final parentId = body['parentConversationId']?.toString();
        if (parentId != null &&
            parentId.isNotEmpty &&
            body['baseTrajectoryIdentifier'] != null &&
            forkParentHistoryOnStart) {
          stepsByCascade[id] = [
            for (final step in stepsByCascade[parentId] ?? const [])
              Map<String, dynamic>.from(step),
          ];
          genMetadataByCascade[id] = [
            for (final meta in genMetadataByCascade[parentId] ?? const [])
              Map<String, dynamic>.from(meta),
          ];
        } else {
          stepsByCascade.putIfAbsent(id, () => []);
        }
        data = {'cascadeId': id};
      case 'SendUserCascadeMessage':
        data = const {};
      case 'GetSlashCommands':
        data = const {'slashCommands': []};
      default:
        data = const {};
    }
    enqueueEvent(
      CoreEvent.fromJson({
        'type': 'rpcResult',
        'requestId': requestId,
        'ok': true,
        'data': data,
      }),
    );
  }
}

class _TestCtrl extends HermeticTestController {
  _TestCtrl({required super.backend});

  void setRunState(String cascadeId, {required bool idle, String status = ''}) {
    conversationState.setRunState(
      cascadeId,
      (
        status: status.isNotEmpty
            ? status
            : (idle ? 'CASCADE_RUN_STATUS_IDLE' : 'CASCADE_RUN_STATUS_RUNNING'),
        idle: idle,
      ),
    );
  }

  void observeGenMeta(
    String cascadeId,
    List<dynamic> list, {
    bool isRunning = false,
  }) {
    conversationState.observeGeneratorMetadatasModel(
      cascadeId,
      list,
      isRunning: isRunning,
    );
  }

  void observeActiveSteps(String cascadeId, List<ChatStep> steps) {
    for (final step in steps) {
      conversationState.activeStepsByIndex[step.index] = step;
    }
    conversationState.observeStepsModel(
      cascadeId,
      conversationState.activeStepsByIndex.values,
    );
  }

  void observeSplitSteps(String cascadeId, List<ChatStep> steps) {
    for (final step in steps) {
      conversationState.splitStepsByIndex[step.index] = step;
    }
    conversationState.observeStepsModel(
      cascadeId,
      conversationState.splitStepsByIndex.values,
    );
  }

  void setRunningModel(String cascadeId, String label) {
    conversationState.recordRunningModel(cascadeId, label);
  }

  void clearRunning(String cascadeId) {
    conversationState.clearRunningModel(cascadeId);
    messageQueue.updateQueueReadiness(cascadeId, ready: true);
    messageQueue.messageQueues.remove(cascadeId);
  }

  void setExecutionStatus(String status) {
    conversationState.activeExecutionStatus = status;
  }

  List<ModelOption>? _overrideModels;
  bool? _overrideMainRunning;
  bool? _overrideSplitRunning;

  @override
  List<ModelOption> get models => _overrideModels ?? super.models;

  @override
  bool get activeGenerating => _overrideMainRunning ?? super.activeGenerating;

  @override
  bool get activeIsRunning => _overrideMainRunning ?? super.activeIsRunning;

  @override
  bool get splitIsRunning => _overrideSplitRunning ?? super.splitIsRunning;

  void setUiRunning({required bool main, required bool split}) {
    _overrideMainRunning = main;
    _overrideSplitRunning = split;
  }

  void seedUiTestState({
    required List<ModelOption> models,
    required String mainCascadeId,
    required String splitCascadeId,
  }) {
    _overrideModels = models;
    conversationState.activeCascadeId = mainCascadeId;
    conversationState.splitCascadeId = splitCascadeId;
    conversationState.splitIsSideQuestion = true;
    conversationState.seedConversationModel(mainCascadeId, models.first);
  }

  void notifyConversations() {
    notifySlices(
      {ChangeSlice.mainConversation, ChangeSlice.splitConversation},
      shellVisible: true,
      lastError: lastError,
    );
  }
}

void main() {
  Future<void> flush() async {
    for (var i = 0; i < 6; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  test('per-conversation model selection isolates chats, /btw, and global default', () async {
    final backend = _ModelBackend();
    backend.stepsByCascade['chat-a'] = [
      {
        'type': 'CORTEX_STEP_TYPE_USER_INPUT',
        'status': 'CORTEX_STEP_STATUS_DONE',
        'userInput': {'userResponse': 'Hi A'},
      },
      {
        'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
        'status': 'CORTEX_STEP_STATUS_DONE',
        'plannerResponse': {'response': 'Hello from Neon'},
        'metadata': {
          'modelInfo': {'displayName': 'Gemini 4 Neon (High)'},
        },
      },
    ];
    backend.stepsByCascade['chat-b'] = [
      {
        'type': 'CORTEX_STEP_TYPE_USER_INPUT',
        'status': 'CORTEX_STEP_STATUS_DONE',
        'userInput': {'userResponse': 'Hi B'},
      },
      {
        'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
        'status': 'CORTEX_STEP_STATUS_DONE',
        'plannerResponse': {'response': 'Hello from Opus'},
        'metadata': {
          'modelInfo': {'displayName': 'Claude Opus 4.5'},
        },
      },
    ];
    backend.genMetadataByCascade['chat-b'] = [
      {
        'plannerConfig': {'planModel': 'MODEL_CLAUDE_OPUS'},
        'stepIndices': [1],
      },
    ];

    final ctrl = _TestCtrl(backend: backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.refreshModels();
    await flush();

    // Global default starts on recommended model (Neon).
    expect(ctrl.defaultSelectedModelOption?.id, 'MODEL_NEON_HIGH');
    expect(ctrl.selectedModelOption?.id, 'MODEL_NEON_HIGH');

    // Open Chat B -> resolves Opus from its trajectory/metadata without touching global default.
    await ctrl.selectConversation('chat-b');
    await flush();
    expect(ctrl.selectedModelOption?.id, 'MODEL_CLAUDE_OPUS');
    expect(ctrl.defaultSelectedModelOption?.id, 'MODEL_NEON_HIGH');

    // Open Chat A -> resolves Neon.
    await ctrl.selectConversation('chat-a');
    await flush();
    expect(ctrl.selectedModelOption?.id, 'MODEL_NEON_HIGH');

    // Launch /btw from Chat A -> inherits Chat A's Neon, then user switches /btw to Helium.
    final created = await ctrl.askSideQuestion('Quick side question');
    expect(created, isTrue);
    final btwId = ctrl.splitCascadeId!;
    expect(ctrl.splitSelectedModel?.id, 'MODEL_NEON_HIGH');

    final helium = ctrl.models.firstWhere((m) => m.id == 'MODEL_HELIUM_LOW');
    ctrl.selectSplitModel(helium);
    expect(ctrl.splitSelectedModel?.id, 'MODEL_HELIUM_LOW');

    // Main Chat A, Chat B, and global default MUST remain unaffected by /btw picking Helium.
    expect(ctrl.selectedModelOption?.id, 'MODEL_NEON_HIGH');
    expect(ctrl.modelForConversation('chat-b')?.id, 'MODEL_CLAUDE_OPUS');
    expect(ctrl.defaultSelectedModelOption?.id, 'MODEL_NEON_HIGH');

    // Sending a follow-up in /btw uses Helium; sending in Chat A uses Neon.
    backend.calls.clear();
    await ctrl.sendSplitMessage('Follow up in btw', forceImmediate: true);
    await ctrl.sendMessage('Main message in chat A');

    final sendCalls = backend.calls
        .where((c) => c.method == 'SendUserCascadeMessage')
        .toList();
    expect(sendCalls, hasLength(2));
    final btwSend = sendCalls.firstWhere((c) => c.body['cascadeId'] == btwId);
    final mainSend = sendCalls.firstWhere((c) => c.body['cascadeId'] == 'chat-a');
    expect(
      ((btwSend.body['cascadeConfig'] as Map)['plannerConfig']
          as Map)['requestedModel'],
      {'model': 'MODEL_HELIUM_LOW'},
    );
    expect(
      ((mainSend.body['cascadeConfig'] as Map)['plannerConfig']
          as Map)['requestedModel'],
      {'model': 'MODEL_NEON_HIGH'},
    );

    // A second /btw started from Chat A inherits Chat A's Neon, NOT the previous /btw's Helium.
    await ctrl.askSideQuestion('Second side question');
    expect(ctrl.splitSelectedModel?.id, 'MODEL_NEON_HIGH');

    // Reopening the first /btw restores its Helium selection.
    await ctrl.openSplitConversation(btwId, isSideQuestion: true);
    await flush();
    expect(ctrl.splitSelectedModel?.id, 'MODEL_HELIUM_LOW');
  });

  test('explicit user pick in a conversation is not reverted by stale generator metadata', () async {
    final backend = _ModelBackend();
    backend.stepsByCascade['chat-c'] = [
      {
        'type': 'CORTEX_STEP_TYPE_USER_INPUT',
        'status': 'CORTEX_STEP_STATUS_DONE',
        'userInput': {'userResponse': 'Turn 1'},
      },
      {
        'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
        'status': 'CORTEX_STEP_STATUS_DONE',
        'plannerResponse': {'response': 'Reply 1'},
        'metadata': {
          'modelInfo': {'displayName': 'Gemini 4 Neon (High)'},
        },
      },
    ];
    backend.genMetadataByCascade['chat-c'] = [
      {
        'plannerConfig': {'planModel': 'MODEL_NEON_HIGH'},
        'stepIndices': [1],
      },
    ];

    final ctrl = _TestCtrl(backend: backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.refreshModels();
    await ctrl.selectConversation('chat-c');
    await flush();
    expect(ctrl.selectedModelOption?.id, 'MODEL_NEON_HIGH');

    // User manually switches chat-c to Opus.
    final opus = ctrl.models.firstWhere((m) => m.id == 'MODEL_CLAUDE_OPUS');
    ctrl.selectModel(opus);
    expect(ctrl.selectedModelOption?.id, 'MODEL_CLAUDE_OPUS');
    // Global default stays Neon!
    expect(ctrl.defaultSelectedModelOption?.id, 'MODEL_NEON_HIGH');

    // Stale historical metadata for step 1 must NOT revert the manual Opus pick.
    ctrl.observeGenMeta('chat-c', backend.genMetadataByCascade['chat-c']!);
    expect(ctrl.selectedModelOption?.id, 'MODEL_CLAUDE_OPUS');

    // Metadata from the same turn (even with a larger step index) updates only
    // the running model label and keeps the manual Opus pick for the next send.
    ctrl.observeGenMeta(
      'chat-c',
      [
        {
          'plannerConfig': {'planModel': 'MODEL_HELIUM_LOW'},
          'stepIndices': [3],
        },
      ],
      isRunning: true,
    );
    expect(ctrl.selectedModelOption?.id, 'MODEL_CLAUDE_OPUS');

    // Once a real new user turn (step 2 userInput -> step 3 Helium) runs,
    // trajectory observation unlocks the manual pick and reflects Helium.
    ctrl.observeActiveSteps('chat-c', [
      ChatStep.fromJson(2, {
        'type': 'CORTEX_STEP_TYPE_USER_INPUT',
        'userInput': {'userResponse': 'Prompt 2'},
      }),
      ChatStep.fromJson(3, {
        'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
        'status': 'CORTEX_STEP_STATUS_DONE',
        'plannerResponse': {'response': 'Reply 2'},
        'metadata': {
          'modelInfo': {
            'model': 'MODEL_HELIUM_LOW',
            'displayName': 'Gemini 4 Helium (Low)',
          },
        },
      }),
    ]);
    expect(ctrl.selectedModelOption?.id, 'MODEL_HELIUM_LOW');
  });

  test('runningModelLabel reflects the model executing the turn even if picker changes mid-turn', () async {
    final backend = _ModelBackend();
    backend.stepsByCascade['chat-run'] = const [];

    final ctrl = _TestCtrl(backend: backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.refreshModels();
    await ctrl.selectConversation('chat-run');
    await flush();

    // Start turn on Neon.
    await ctrl.sendMessage('Do work');
    ctrl.setRunState('chat-run', idle: false);
    expect(ctrl.activeRunningModelLabel, 'Gemini 4 Neon (High)');

    // User switches picker to Opus for the next message while Neon is still executing.
    final opus = ctrl.models.firstWhere((m) => m.id == 'MODEL_CLAUDE_OPUS');
    ctrl.selectModel(opus);
    expect(ctrl.selectedModelOption?.id, 'MODEL_CLAUDE_OPUS');
    expect(ctrl.activeRunningModelLabel, 'Gemini 4 Neon (High)');

    // Once idle, running model indicator clears.
    ctrl.setRunState('chat-run', idle: true);
    ctrl.clearRunning('chat-run');
    expect(ctrl.activeRunningModelLabel, isNull);
  });

  testWidgets(
    'ChatComposer and SplitChatPane show active running model badge while generating',
    (tester) async {
      final backend = _ModelBackend();
      final ctrl = _TestCtrl(backend: backend);
      addTearDown(ctrl.dispose);

      ctrl.seedUiTestState(
        models: [
          ModelOption.fromJson(_neonJson),
          ModelOption.fromJson(_heliumJson),
          ModelOption.fromJson(_opusJson),
        ],
        mainCascadeId: 'main-1',
        splitCascadeId: 'split-1',
      );
      ctrl.selectSplitModel(
        ctrl.models.firstWhere((m) => m.id == 'MODEL_HELIUM_LOW'),
      );
      ctrl.setRunningModel('main-1', 'Gemini 4 Neon (High)');
      ctrl.setRunningModel('split-1', 'Gemini 4 Helium (Low)');
      ctrl.setRunState('main-1', idle: false);
      ctrl.setRunState('split-1', idle: false);
      ctrl.setUiRunning(main: true, split: true);
      ctrl.setExecutionStatus('Generating response…');

      await tester.pumpWidget(
        MaterialApp(
          theme: buildAgyTheme(
            seedColor: Colors.blue,
            brightness: Brightness.dark,
          ),
          home: Scaffold(
            body: Row(
              children: [
                Expanded(
                  child: Align(
                    alignment: Alignment.bottomCenter,
                    child: ListenableBuilder(
                      listenable: ctrl.mainConversationChanges,
                      builder: (context, _) => ChatComposer(
                        controller: ctrl,
                        onSend: (_, _) async {},
                        onOpenPlugins: () {},
                        isEmptyDraft: false,
                      ),
                    ),
                  ),
                ),
                SizedBox(
                  width: 360,
                  child: SplitChatPane(
                    controller: ctrl,
                    onOpenFile: (_) {},
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      expect(
        find.byKey(const ValueKey('active_running_model_pill')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('active_running_model_pill')),
          matching: find.text('Gemini 4 Neon (High)'),
        ),
        findsOneWidget,
      );

      expect(
        find.byKey(const ValueKey('split_running_status_strip')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('split_running_model_pill')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('split_running_model_pill')),
          matching: find.text('Gemini 4 Helium (Low)'),
        ),
        findsOneWidget,
      );

      // Stop running and verify both running badges hide cleanly.
      ctrl.setRunState('main-1', idle: true);
      ctrl.setRunState('split-1', idle: true);
      ctrl.setUiRunning(main: false, split: false);
      ctrl.setExecutionStatus('');
      ctrl.clearRunning('main-1');
      ctrl.clearRunning('split-1');
      ctrl.notifyConversations();
      await tester.pump();

      expect(
        find.byKey(const ValueKey('active_running_model_pill')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('split_running_model_pill')),
        findsNothing,
      );
    },
  );

  test('remoteCascadeModelConfigOverride scopes Cloud drafts and Cloud chats separately from local', () async {
    final backend = _ModelBackend();
    backend.remoteOverrideModels = const [
      {
        'label': 'Cloud Gemini Pro',
        'modelId': 'MODEL_CLOUD_PRO',
        'modelOrAlias': {'model': 'MODEL_CLOUD_PRO'},
        'isRecommended': true,
      },
      {
        'label': 'Cloud Gemini Flash',
        'modelId': 'MODEL_CLOUD_FLASH',
        'modelOrAlias': {'model': 'MODEL_CLOUD_FLASH'},
      },
    ];
    final ctrl = _TestCtrl(backend: backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.refreshAuthAndProfile();
    await ctrl.refreshModels();
    await flush();

    // Local draft uses local models and local default (Neon).
    expect(ctrl.activeModels.map((m) => m.id), [
      'MODEL_NEON_HIGH',
      'MODEL_HELIUM_LOW',
      'MODEL_CLAUDE_OPUS',
    ]);
    expect(ctrl.selectedModelOption?.id, 'MODEL_NEON_HIGH');

    // Switch draft to Cloud mode -> switches to remote override models without touching local default.
    ctrl.setExecutionMode('cloud');
    expect(ctrl.activeModels.map((m) => m.id), [
      'MODEL_CLOUD_PRO',
      'MODEL_CLOUD_FLASH',
    ]);
    expect(ctrl.selectedModelOption?.id, 'MODEL_CLOUD_PRO');

    // Pick Cloud Flash on the Cloud draft -> local default stays Neon!
    ctrl.selectModel(
      ctrl.activeModels.firstWhere((m) => m.id == 'MODEL_CLOUD_FLASH'),
    );
    expect(ctrl.selectedModelOption?.id, 'MODEL_CLOUD_FLASH');
    expect(ctrl.defaultSelectedModelOption?.id, 'MODEL_NEON_HIGH');

    // Switching back to local restores local models and Neon.
    ctrl.setExecutionMode('local');
    expect(ctrl.selectedModelOption?.id, 'MODEL_NEON_HIGH');
    expect(ctrl.activeModels.map((m) => m.id), contains('MODEL_CLAUDE_OPUS'));
  });

  test('forked /btw side question keeps main chat selected model even when parent history used another model', () async {
    final backend = _ModelBackend()..forkParentHistoryOnStart = true;
    backend.stepsByCascade['parent-neon'] = [
      {
        'type': 'CORTEX_STEP_TYPE_USER_INPUT',
        'status': 'CORTEX_STEP_STATUS_DONE',
        'userInput': {'userResponse': 'Earlier task'},
      },
      {
        'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
        'status': 'CORTEX_STEP_STATUS_DONE',
        'plannerResponse': {'response': 'Done with Neon'},
        'metadata': {
          'modelInfo': {
            'model': 'MODEL_NEON_HIGH',
            'displayName': 'Gemini 4 Neon (High)',
          },
        },
      },
    ];
    backend.genMetadataByCascade['parent-neon'] = [
      {
        'plannerConfig': {'planModel': 'MODEL_NEON_HIGH'},
        'stepIndices': [1],
      },
    ];

    final ctrl = _TestCtrl(backend: backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.refreshModels();
    await ctrl.selectConversation('parent-neon');
    await flush();

    // Parent history resolved to Neon, then user switches main chat to Helium.
    expect(ctrl.selectedModelOption?.id, 'MODEL_NEON_HIGH');
    final helium = ctrl.models.firstWhere((m) => m.id == 'MODEL_HELIUM_LOW');
    ctrl.selectModel(helium);
    expect(ctrl.selectedModelOption?.id, 'MODEL_HELIUM_LOW');

    // Open an empty /btw side question (clones parent Neon steps & metadata).
    final opened = await ctrl.askSideQuestion('');
    expect(opened, isTrue);
    await flush();
    final btwId = ctrl.splitCascadeId!;

    // Cloned Neon steps/metadata MUST NOT overwrite Helium in the side question.
    expect(ctrl.splitSelectedModel?.id, 'MODEL_HELIUM_LOW');

    // Stale forked generatorMetadata pushed while running must NOT clobber running label.
    ctrl.setRunState(btwId, idle: false);
    ctrl.observeGenMeta(
      btwId,
      backend.genMetadataByCascade[btwId]!,
      isRunning: true,
    );
    expect(ctrl.splitSelectedModel?.id, 'MODEL_HELIUM_LOW');
    expect(ctrl.splitRunningModelLabel, 'Gemini 4 Helium (Low)');

    // Sending the side question uses Helium (not Neon).
    ctrl.setRunState(btwId, idle: true);
    backend.calls.clear();
    await ctrl.sendSplitMessage('Anything left?', forceImmediate: true);
    final send = backend.calls
        .where((c) => c.method == 'SendUserCascadeMessage')
        .single;
    expect(send.body['cascadeId'], btwId);
    expect(
      ((send.body['cascadeConfig'] as Map)['plannerConfig']
          as Map)['requestedModel'],
      {'model': 'MODEL_HELIUM_LOW'},
    );

    // When the server emits side_question_boundary AFTER the first own user
    // question (idx 2 own user -> idx 3 boundary -> idx 4 own Opus reply),
    // observeStepsModel must keep idx 2 as own user turn and unlock the pick lock.
    ctrl.observeSplitSteps(btwId, [
      ChatStep.fromJson(2, {
        'type': 'CORTEX_STEP_TYPE_USER_INPUT',
        'status': 'CORTEX_STEP_STATUS_DONE',
        'userInput': {'userResponse': 'Anything left?'},
      }),
      ChatStep.fromJson(3, {
        'type': 'CORTEX_STEP_TYPE_EPHEMERAL_MESSAGE',
        'status': 'CORTEX_STEP_STATUS_DONE',
        'ephemeralMessage': {'source': 'side_question_boundary'},
      }),
      ChatStep.fromJson(4, {
        'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
        'status': 'CORTEX_STEP_STATUS_DONE',
        'plannerResponse': {'response': 'Reply from Opus'},
        'metadata': {
          'modelInfo': {
            'model': 'MODEL_CLAUDE_OPUS',
            'displayName': 'Claude Opus 4.5',
          },
        },
      }),
    ]);
    expect(ctrl.splitSelectedModel?.id, 'MODEL_CLAUDE_OPUS');
  });
}
