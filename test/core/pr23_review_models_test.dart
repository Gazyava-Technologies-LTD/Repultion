import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _ModelsReviewController extends HermeticTestController {
  _ModelsReviewController({
    required super.backend,
    this.rpcHandler,
  });

  final Future<Map<String, dynamic>> Function(
    String method,
    Map<String, dynamic> body,
  )?
  rpcHandler;

  final List<({String method, Map<String, dynamic> body})> calls = [];

  void setActiveStep(int index, ChatStep step) {
    conversationState.activeStepsByIndex[index] = step;
  }

  void observeActiveSteps(String cid) {
    conversationState.observeStepsModel(
      cid,
      conversationState.activeStepsByIndex.values,
    );
  }

  void observeMetadata(
    String cid,
    List<dynamic> list, {
    bool isRunning = false,
  }) {
    conversationState.observeGeneratorMetadatasModel(
      cid,
      list,
      isRunning: isRunning,
    );
  }

  String? runningLabel(String cid) => conversationState.runningModelLabels[cid];

  void clearModelState(String cid) =>
      conversationState.clearConversationModelState(cid);

  void pickModelFor(String cid, ModelOption model) =>
      conversationState.pickModelForConversation(cid, model);

  void loadPrefs(String dir) =>
      settingsController.loadUiPreferences(dir, homeDir: dir);

  Future<void> flushUiPrefs() => settingsController.flushUiPreferences();

  List<ModelOption> get remoteModelList => accountController.remoteModels;

  void replaceServerModels(List<ModelOption> next) {
    accountController.models = next;
  }

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    final copy = Map<String, dynamic>.from(body);
    calls.add((method: method, body: copy));
    if (rpcHandler != null) return rpcHandler!(method, copy);
    return const {};
  }
}

Map<String, dynamic> _standardModelConfigs() => {
  'clientModelConfigs': [
    {
      'label': 'Gemini 4 Neon',
      'modelId': 'MODEL_NEON',
      'modelOrAlias': {'model': 'MODEL_NEON'},
      'isRecommended': true,
    },
    {
      'label': 'Claude Opus',
      'modelId': 'MODEL_OPUS',
      'modelOrAlias': {'model': 'MODEL_OPUS'},
    },
    {
      'label': 'Gemini 4 Helium',
      'modelId': 'MODEL_HELIUM',
      'modelOrAlias': {'model': 'MODEL_HELIUM'},
    },
    {
      'label': 'Orchestrator (Neon)',
      'modelId': 'MODEL_ORCHESTRATOR_NEON',
      'modelOrAlias': {'model': 'MODEL_ORCHESTRATOR_NEON'},
    },
    {
      'label': 'Alias Only Fast',
      'modelId': 'MODEL_ALIAS_FAST',
      'modelOrAlias': {'alias': 'MODEL_ALIAS_FAST'},
    },
  ],
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('PR #23 model & settings fixes (items 6-13)', () {
    test(
      '6. manual model pick stays pinned across more steps and metadata of the same running turn while updating running badge',
      () async {
        final backend = FakeNativeBackend(
          nativeLoaded: false,
          serverState: 'running',
        );
        final ctrl = _ModelsReviewController(
          backend: backend,
          rpcHandler: (method, body) async {
            if (method == 'GetAuthStatus') {
              return {'authResult': {'hasValidAuth': true}};
            }
            if (method == 'GetCascadeModelConfigData') {
              return _standardModelConfigs();
            }
            if (method == 'GetAllCascadeTrajectories') {
              return {
                'trajectorySummaries': {
                  'conv-1': {
                    'summary': 'Turn test',
                    'status': 'CASCADE_RUN_STATUS_RUNNING',
                  },
                },
              };
            }
            return const {};
          },
        );
        addTearDown(ctrl.dispose);
        await ctrl.initialize();
        await ctrl.refreshModels();
        await ctrl.selectConversation('conv-1');

        final opus = ctrl.models.firstWhere((m) => m.id == 'MODEL_OPUS');

        // Turn 1: user at step 0, Neon running at step 1.
        final step0 = ChatStep.fromJson(0, {
          'type': 'CORTEX_STEP_TYPE_USER_INPUT',
          'userInput': {'userResponse': 'hi'},
        });
        final step1 = ChatStep.fromJson(1, {
          'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
          'status': 'CORTEX_STEP_STATUS_RUNNING',
          'metadata': {
            'modelInfo': {'model': 'MODEL_NEON', 'displayName': 'Gemini 4 Neon'},
          },
          'plannerResponse': {'response': 'working'},
        });
        ctrl.setActiveStep(0, step0);
        ctrl.setActiveStep(1, step1);
        ctrl.observeActiveSteps('conv-1');
        expect(ctrl.selectedModelOption?.id, 'MODEL_NEON');

        // User picks Opus for next message while Neon is still responding.
        ctrl.selectModel(opus);
        expect(ctrl.selectedModelOption?.id, 'MODEL_OPUS');

        // Step 2 of the SAME turn arrives from Neon, plus generator metadata from Neon.
        final step2 = ChatStep.fromJson(2, {
          'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
          'status': 'CORTEX_STEP_STATUS_RUNNING',
          'metadata': {
            'modelInfo': {'model': 'MODEL_NEON', 'displayName': 'Gemini 4 Neon'},
          },
          'plannerResponse': {'response': 'still working'},
        });
        ctrl.setActiveStep(2, step2);
        ctrl.observeActiveSteps('conv-1');
        ctrl.observeMetadata(
          'conv-1',
          [
            {
              'plannerConfig': {'planModel': 'MODEL_NEON'},
              'stepIndices': [1, 2],
            },
          ],
          isRunning: true,
        );

        // Running badge reports Neon, but picker stays Opus!
        expect(ctrl.runningLabel('conv-1'), 'Gemini 4 Neon');
        expect(ctrl.selectedModelOption?.id, 'MODEL_OPUS');

        // Next outgoing message MUST use Opus.
        ctrl.calls.clear();
        await ctrl.sendMessage('Next turn', forceImmediate: true);
        final send = ctrl.calls.firstWhere(
          (c) => c.method == 'SendUserCascadeMessage',
        );
        final planner =
            (send.body['cascadeConfig'] as Map)['plannerConfig'] as Map;
        expect(planner['planModel'], 'MODEL_OPUS');
      },
    );

    test(
      '7 & 8. custom model survives new chat & reopen, separates UI id from protocol alias/enum, and rejects unknown base',
      () async {
        final backend = FakeNativeBackend(
          nativeLoaded: false,
          serverState: 'running',
        );
        final ctrl = _ModelsReviewController(
          backend: backend,
          rpcHandler: (method, body) async {
            if (method == 'GetAuthStatus') {
              return {'authResult': {'hasValidAuth': true}};
            }
            if (method == 'GetCascadeModelConfigData') {
              return _standardModelConfigs();
            }
            if (method == 'StartCascade') {
              return {'cascadeId': 'new-custom-cid'};
            }
            if (method == 'GetCascadeTrajectoryGeneratorMetadata') {
              return {
                'generatorMetadata': [
                  {
                    'plannerConfig': {
                      'planModel': 'MODEL_NEON',
                      'modelName': 'ft-neon-v2',
                      'customModelInfoOverride': {
                        'displayName': 'My Custom X',
                        'chatModelName': 'ft-neon-v2',
                        'modelName': 'ft-neon-v2',
                        'modelId': 'MODEL_NEON',
                      },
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
        await ctrl.refreshModels();

        // Save custom model with explicit base MODEL_NEON.
        expect(
          ctrl.saveCustomModel(
            const CustomModelConfig(
              label: 'My Custom X',
              modelName: 'ft-neon-v2',
              baseModelId: 'MODEL_NEON',
            ),
          ),
          isTrue,
        );
        final customX = ctrl.activeModels.firstWhere(
          (m) => m.id == 'custom:My Custom X',
        );
        // Select on new local draft -> must stick (not fall back to recommended).
        ctrl.selectModel(customX);
        expect(ctrl.selectedModelOption?.id, 'custom:My Custom X');

        // First send in new chat uses customModelInfoOverride + valid base enum.
        ctrl.calls.clear();
        await ctrl.sendMessage('Hello custom');
        final firstSend = ctrl.calls.firstWhere(
          (c) => c.method == 'SendUserCascadeMessage',
        );
        final planner1 =
            (firstSend.body['cascadeConfig'] as Map)['plannerConfig'] as Map;
        expect(planner1['planModel'], 'MODEL_NEON');
        expect(planner1['requestedModel'], {'model': 'MODEL_NEON'});
        expect(planner1['modelName'], 'ft-neon-v2');
        expect(
          (planner1['customModelInfoOverride'] as Map)['displayName'],
          'My Custom X',
        );

        // Reopen: clear in-memory conversation model, observe metadata with BOTH customModelInfoOverride and planModel.
        ctrl.clearModelState('new-custom-cid');
        ctrl.observeMetadata(
          'new-custom-cid',
          [
            {
              'plannerConfig': {
                'planModel': 'MODEL_NEON',
                'modelName': 'ft-neon-v2',
                'customModelInfoOverride': {
                  'displayName': 'My Custom X',
                  'modelName': 'ft-neon-v2',
                },
              },
            },
          ],
        );
        expect(
          ctrl.modelForConversation('new-custom-cid')?.id,
          'custom:My Custom X',
        );

        // Item 8: alias-only base preserves {'alias': ...} in both SendUserCascadeMessage and GetSlashCommands.
        expect(
          ctrl.saveCustomModel(
            const CustomModelConfig(
              label: 'Alias Custom',
              modelName: 'alias-ft',
              baseModelId: 'MODEL_ALIAS_FAST',
            ),
          ),
          isTrue,
        );
        final aliasCustom = ctrl.activeModels.firstWhere(
          (m) => m.id == 'custom:Alias Custom',
        );
        expect(aliasCustom.modelEnum, isNull);
        expect(aliasCustom.alias, 'MODEL_ALIAS_FAST');
        expect(aliasCustom.toRequestedModelOrAliasJson(), {
          'alias': 'MODEL_ALIAS_FAST',
        });

        ctrl.calls.clear();
        ctrl.selectModel(aliasCustom);
        await ctrl.refreshSlashCommands(force: true);
        final slashCall = ctrl.calls.firstWhere(
          (c) => c.method == 'GetSlashCommands',
        );
        final slashPlanner =
            (slashCall.body['cascadeConfig'] as Map)['plannerConfig'] as Map;
        expect(slashPlanner['requestedModel'], {'alias': 'MODEL_ALIAS_FAST'});
        expect(slashPlanner.containsKey('planModel'), isFalse);

        // Item 8: unknown baseModelId is refused before sending and skips GetSlashCommands.
        expect(
          ctrl.saveCustomModel(
            const CustomModelConfig(
              label: 'Broken Base',
              modelName: 'broken-ft',
              baseModelId: 'MODEL_UNKNOWN_404',
            ),
          ),
          isTrue,
        );
        final broken = ctrl.activeModels.firstWhere(
          (m) => m.id == 'custom:Broken Base',
        );
        expect(broken.hasValidProtocolModel, isFalse);
        expect(broken.toRequestedModelOrAliasJson(), isNull);

        ctrl.selectModel(broken);
        ctrl.calls.clear();
        await ctrl.refreshSlashCommands(force: true);
        expect(
          ctrl.calls.where((c) => c.method == 'GetSlashCommands'),
          isEmpty,
        );
        await ctrl.sendMessage('Should not send', forceImmediate: true);
        expect(
          ctrl.calls.where((c) => c.method == 'SendUserCascadeMessage'),
          isEmpty,
        );
        expect(ctrl.lastError, contains('unknown or unavailable base model'));

        // Empty baseModelId with no server models never emits 'custom:...' into requestedModel.
        const emptyBaseOpt = CustomModelConfig(
          label: 'No Base',
          modelName: 'nobase-ft',
        );
        final withoutServer = emptyBaseOpt.toModelOption(baseModels: const []);
        expect(withoutServer.hasValidProtocolModel, isFalse);
        expect(withoutServer.toRequestedModelOrAliasJson(), isNull);
        await ctrl.flushUiPrefs();
      },
    );

    test(
      '9. custom model rename rejects collisions, preserves thinkingLevel, caps UTF-8 size, and preserves oversized file on read error',
      () async {
        final tmp = Directory.systemTemp.createTempSync('agy-prefs-guard-');
        addTearDown(() {
          if (tmp.existsSync()) tmp.deleteSync(recursive: true);
        });
        final backend = FakeNativeBackend(
          nativeLoaded: false,
          serverState: 'stopped',
          initialSettings: const ClientSettings(autoStartServer: false),
        );
        final ctrl = _ModelsReviewController(backend: backend);
        addTearDown(ctrl.dispose);
        await ctrl.initialize();
        ctrl.loadPrefs(tmp.path);

        expect(
          ctrl.saveCustomModel(
            const CustomModelConfig(
              label: 'A',
              modelName: 'model-a',
              thinkingLevel: 'HIGH',
            ),
          ),
          isTrue,
        );
        expect(
          ctrl.saveCustomModel(
            const CustomModelConfig(
              label: 'B',
              modelName: 'model-b',
              thinkingLevel: 'MEDIUM',
            ),
          ),
          isTrue,
        );

        // Renaming B -> A must be rejected without duplicating or deleting B.
        expect(
          ctrl.saveCustomModel(
            const CustomModelConfig(
              label: 'A',
              modelName: 'model-b',
              thinkingLevel: 'MEDIUM',
            ),
            oldLabel: 'B',
          ),
          isFalse,
        );
        expect(ctrl.customModels.map((c) => c.label).toList(), ['A', 'B']);

        // Oversized custom model rejected before mutating state.
        final hugeName = 'x' * 70000;
        expect(
          ctrl.saveCustomModel(
            CustomModelConfig(label: 'Huge', modelName: hugeName),
          ),
          isFalse,
        );
        expect(ctrl.customModels.map((c) => c.label).toList(), ['A', 'B']);

        // Flush queued write deterministically before overwriting with oversized file (> 65536 bytes).
        await ctrl.flushUiPrefs();
        final prefsFile = File(p.join(tmp.path, 'ui_preferences.json'));
        final oversizedContent = jsonEncode({
          'customModels': [
            {'label': 'Big', 'modelName': 'y' * 66000},
          ],
        });
        prefsFile.writeAsStringSync(oversizedContent);
        final originalSize = prefsFile.lengthSync();
        expect(originalSize, greaterThan(65536));

        // Reloading oversized file + consuming greeting must NOT overwrite/truncate original file.
        ctrl.loadPrefs(tmp.path);
        ctrl.consumeHomeGreetingIndex();
        await ctrl.flushUiPrefs();
        expect(prefsFile.lengthSync(), originalSize);
      },
    );

    test(
      '10. remote model catalog updates independently of local refreshModels, clears when override removed, and skips disabled models',
      () async {
        final localGate = Completer<Map<String, dynamic>>();
        final userStatusGate = Completer<Map<String, dynamic>>();
        var includeRemoteOverride = true;

        final backend = FakeNativeBackend(
          nativeLoaded: false,
          serverState: 'running',
        );
        final ctrl = _ModelsReviewController(
          backend: backend,
          rpcHandler: (method, body) async {
            if (method == 'GetAuthStatus') {
              return {'authResult': {'hasValidAuth': true}};
            }
            if (method == 'GetCascadeModelConfigData') {
              if (!localGate.isCompleted) return localGate.future;
              return _standardModelConfigs();
            }
            if (method == 'GetUserStatus') {
              if (!userStatusGate.isCompleted) return userStatusGate.future;
              return {
                'userStatus': {
                  'email': 'u@example.com',
                  if (includeRemoteOverride)
                    'remoteCascadeModelConfigOverride': {
                      'clientModelConfigs': [
                        {
                          'label': 'Cloud Only Model',
                          'modelId': 'MODEL_CLOUD_ONLY',
                          'modelOrAlias': {'model': 'MODEL_CLOUD_ONLY'},
                          'isRecommended': true,
                        },
                      ],
                    },
                },
              };
            }
            return const {};
          },
        );
        addTearDown(ctrl.dispose);
        await ctrl.initialize();

        // Start refreshAuthAndProfile and refreshModels concurrently; finish local FIRST.
        final authFut = ctrl.refreshAuthAndProfile();
        final modelsFut = ctrl.refreshModels();

        localGate.complete(_standardModelConfigs());
        await modelsFut;

        userStatusGate.complete({
          'userStatus': {
            'email': 'u@example.com',
            'remoteCascadeModelConfigOverride': {
              'clientModelConfigs': [
                {
                  'label': 'Cloud Only Model',
                  'modelId': 'MODEL_CLOUD_ONLY',
                  'modelOrAlias': {'model': 'MODEL_CLOUD_ONLY'},
                  'isRecommended': true,
                },
              ],
            },
          },
        });
        await authFut;

        expect(
          ctrl.remoteModelList.map((m) => m.id),
          ['MODEL_CLOUD_ONLY'],
        );

        // Removing remoteCascadeModelConfigOverride clears remoteModels.
        includeRemoteOverride = false;
        await ctrl.refreshAuthAndProfile();
        expect(ctrl.remoteModelList, isEmpty);

        // Disabled model replacement in _resolveFreshModelOption.
        final opus = ctrl.models.firstWhere((m) => m.id == 'MODEL_OPUS');
        ctrl.pickModelFor('conv-dis', opus);
        ctrl.replaceServerModels([
          const ModelOption(
            label: 'Claude Opus',
            id: 'MODEL_OPUS',
            modelEnum: 'MODEL_OPUS',
            disabled: true,
          ),
          const ModelOption(
            label: 'Gemini 4 Neon',
            id: 'MODEL_NEON',
            modelEnum: 'MODEL_NEON',
            isRecommended: true,
          ),
        ]);
        expect(ctrl.modelForConversation('conv-dis')?.id, 'MODEL_NEON');
      },
    );

    test(
      '11 & 12. slash commands sync across local chat switches, executor changes, and draft return; modelSelectorLock propagates to both panes',
      () async {
        final backend = FakeNativeBackend(
          nativeLoaded: false,
          serverState: 'running',
        );
        final ctrl = _ModelsReviewController(
          backend: backend,
          rpcHandler: (method, body) async {
            if (method == 'GetAuthStatus') {
              return {'authResult': {'hasValidAuth': true}};
            }
            if (method == 'GetCascadeModelConfigData') {
              return _standardModelConfigs();
            }
            if (method == 'GetAllCascadeTrajectories') {
              return {
                'trajectorySummaries': {
                  'conv-a': {'summary': 'A'},
                  'conv-b': {'summary': 'B'},
                },
              };
            }
            if (method == 'GetSlashCommands') {
              final planModel =
                  ((body['cascadeConfig'] as Map)['plannerConfig']
                      as Map)['planModel'];
              return {
                'commands': [
                  {'name': '/cmd_$planModel', 'description': 'for $planModel'},
                ],
              };
            }
            return const {};
          },
        );
        addTearDown(ctrl.dispose);
        await ctrl.initialize();
        await ctrl.refreshModels();

        final neon = ctrl.models.firstWhere((m) => m.id == 'MODEL_NEON');
        final helium = ctrl.models.firstWhere((m) => m.id == 'MODEL_HELIUM');
        final orch = ctrl.models.firstWhere((m) => m.isOrchestrator);

        ctrl.pickModelFor('conv-a', neon);
        ctrl.pickModelFor('conv-b', helium);

        await ctrl.selectConversation('conv-a');
        await Future<void>.delayed(Duration.zero);
        expect(ctrl.slashCommands.map((c) => c.name), ['/cmd_MODEL_NEON']);

        // Switch local A -> local B: commands must update to Helium.
        ctrl.calls.clear();
        await ctrl.selectConversation('conv-b');
        await Future<void>.delayed(Duration.zero);
        expect(ctrl.slashCommands.map((c) => c.name), ['/cmd_MODEL_HELIUM']);

        // Re-requesting with unchanged config deduplicates.
        ctrl.calls.clear();
        await ctrl.refreshSlashCommands();
        expect(
          ctrl.calls.where((c) => c.method == 'GetSlashCommands'),
          isEmpty,
        );

        // Changing orchestrator executor updates slash commands.
        ctrl.selectModel(orch);
        await Future<void>.delayed(Duration.zero);
        ctrl.calls.clear();
        ctrl.selectOrchestratorExecutor(neon);
        await Future<void>.delayed(Duration.zero);
        expect(
          ctrl.calls.where((c) => c.method == 'GetSlashCommands'),
          hasLength(1),
        );

        // Returning to draft syncs slash commands back to draft model (Neon).
        ctrl.calls.clear();
        ctrl.startNewDraft();
        await Future<void>.delayed(Duration.zero);
        expect(ctrl.slashCommands.map((c) => c.name), ['/cmd_MODEL_NEON']);

        // Item 12: host-driven modelSelectorLock UI API (no language_server RPC emits it yet;
        // verifies local lock propagation to active/split panes and clean clearing).
        await ctrl.selectConversation('conv-a');
        await ctrl.openSplitConversation('conv-b');
        ctrl.setModelSelectorLock(
          'conv-a',
          reason: 'Locked by policy',
          modelLabel: 'Gemini 4 Neon',
        );
        ctrl.setModelSelectorLock('conv-b', reason: 'Locked split');
        expect(ctrl.activeModelSelectorLock?.reason, 'Locked by policy');
        expect(ctrl.splitModelSelectorLock?.reason, 'Locked split');

        ctrl.clearModelSelectorLock('conv-a');
        ctrl.clearModelSelectorLock('conv-b');
        expect(ctrl.activeModelSelectorLock, isNull);
        expect(ctrl.splitModelSelectorLock, isNull);
      },
    );
  });
}
