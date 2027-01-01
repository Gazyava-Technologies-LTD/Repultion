import 'package:agy_client/core/models.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/model_picker_popover.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _ModesBackend extends FakeNativeBackend {
  _ModesBackend({super.initialSettings})
    : super(
        serverState: 'running',
        nativeLoaded: false,
        supportsEventWakeup: true,
      );

  final List<({String method, Map<String, dynamic> body})> calls = [];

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
      case 'GetCascadeModelConfigData':
        data = {
          'clientModelConfigs': [
            {
              'label': 'Gemini 4 Neon (High)',
              'modelId': 'MODEL_NEON_HIGH',
              'modelOrAlias': {'model': 'MODEL_NEON_HIGH'},
              'isRecommended': true,
            },
            {
              'label': 'Gemini 4 Helium (Low)',
              'modelId': 'MODEL_HELIUM_LOW',
              'modelOrAlias': {'model': 'MODEL_HELIUM_LOW'},
            },
            {
              'label': 'Orchestrator (Neon)',
              'modelId': 'MODEL_ORCHESTRATOR_NEON',
              'modelOrAlias': {'model': 'MODEL_ORCHESTRATOR_NEON'},
            },
          ],
          'modelModes': [
            {
              'id': 'fast',
              'displayName': 'Fast',
              'description': 'Quick everyday answers',
              'defaultModelId': 'MODEL_HELIUM_LOW',
            },
            {
              'id': 'deep',
              'displayName': 'Deep',
              'description': 'Maximum reasoning',
              'defaultModelId': 'MODEL_NEON_HIGH',
            },
          ],
          'deprecatedModelReplacements': {
            'MODEL_OLD_LEGACY': {'newModelId': 'MODEL_HELIUM_LOW'},
          },
        };
      case 'GetCascadeTrajectorySteps':
        data = const {'steps': []};
      case 'GetCascadeTrajectoryGeneratorMetadata':
        data = const {'generatorMetadata': []};
      case 'GetAllCascadeTrajectories':
        data = const {'trajectorySummaries': {}};
      case 'GetSlashCommands':
        data = const {'commands': []};
      case 'SendUserCascadeMessage':
        data = const {};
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

void main() {
  Future<void> flush() async {
    for (var i = 0; i < 6; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  test('deprecatedModelReplacements migrates legacy selection and selectModelMode switches model', () async {
    final backend = _ModesBackend(
      initialSettings: const ClientSettings(
        autoStartServer: false,
        selectedModel: 'MODEL_OLD_LEGACY',
      ),
    );
    final ctrl = HermeticTestController(backend: backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.refreshModels();
    await flush();

    // Deprecated model ID automatically migrated to MODEL_HELIUM_LOW.
    expect(ctrl.defaultSelectedModelOption?.id, 'MODEL_HELIUM_LOW');
    expect(ctrl.modelModes, hasLength(2));
    expect(ctrl.activeModelModeId, 'fast');

    // Switching mode preset selects its defaultModelId.
    ctrl.selectModelMode(ctrl.modelModes.last);
    expect(ctrl.selectedModelOption?.id, 'MODEL_NEON_HIGH');
    expect(ctrl.activeModelModeId, 'deep');
  });

  test('Orchestrator selection sends planExecuteConfig.executionModel in SendUserCascadeMessage', () async {
    final backend = _ModesBackend();
    final ctrl = HermeticTestController(backend: backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.refreshModels();
    await ctrl.selectConversation('orch-1');
    await flush();

    final orch = ctrl.models.firstWhere((m) => m.isOrchestrator);
    final helium = ctrl.models.firstWhere((m) => m.id == 'MODEL_HELIUM_LOW');
    ctrl.selectModel(orch);
    ctrl.selectOrchestratorExecutor(helium);

    backend.calls.clear();
    await ctrl.sendMessage('Plan and execute');

    final send = backend.calls.firstWhere(
      (c) => c.method == 'SendUserCascadeMessage',
    );
    final cascadeCfg = send.body['cascadeConfig'] as Map;
    final planner = cascadeCfg['plannerConfig'] as Map;
    expect(planner['planModel'], 'MODEL_ORCHESTRATOR_NEON');
    expect(planner['planExecuteConfig'], {
      'executionModel': 'MODEL_HELIUM_LOW',
    });
    expect(planner.containsKey('conversational'), isFalse);
    expect(cascadeCfg['conversationHistoryConfig'], isEmpty);
    expect(send.body['customAgentSpec'], {
      'builtinAgent': {
        'defaultAgent': {
          'isGoogle': false,
          'isInteractive': true,
          'surface': 'AGENT_SURFACE_HUB',
          'planExecute': true,
        },
      },
    });

    // Non-orchestrator model omits planExecuteConfig and planExecute.
    await ctrl.selectConversation('regular-1');
    await flush();
    ctrl.selectModel(helium);
    backend.calls.clear();
    await ctrl.sendMessage('Regular turn');
    final regular = backend.calls.firstWhere(
      (c) => c.method == 'SendUserCascadeMessage',
    );
    final regularPlanner =
        (regular.body['cascadeConfig'] as Map)['plannerConfig'] as Map;
    expect(regularPlanner.containsKey('planExecuteConfig'), isFalse);
    expect(regular.body['customAgentSpec'], {
      'builtinAgent': {
        'defaultAgent': {
          'isGoogle': false,
          'isInteractive': true,
          'surface': 'AGENT_SURFACE_HUB',
        },
      },
    });
  });

  testWidgets('ModelPickerButton renders modelModes, orchestrator executor, and honors lockReason', (
    tester,
  ) async {
    final models = [
      const ModelOption(
        label: 'Orchestrator (Neon)',
        id: 'MODEL_ORCHESTRATOR_NEON',
        modelEnum: 'MODEL_ORCHESTRATOR_NEON',
      ),
      const ModelOption(
        label: 'Gemini 4 Helium (Low)',
        id: 'MODEL_HELIUM_LOW',
        modelEnum: 'MODEL_HELIUM_LOW',
      ),
    ];
    const modes = [
      ModelModeOption(
        id: 'fast',
        displayName: 'Fast',
        description: 'Quick mode',
        defaultModelId: 'MODEL_HELIUM_LOW',
      ),
    ];
    ModelModeOption? pickedMode;
    ModelOption? pickedExec;

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAgyTheme(
          seedColor: Colors.blue,
          brightness: Brightness.dark,
        ),
        home: Scaffold(
          body: Align(
            alignment: Alignment.bottomLeft,
            child: ModelPickerButton(
              models: models,
              selected: models.first,
              quotaGroups: const [],
              modelModes: modes,
              activeModelModeId: 'fast',
              onSelectModelMode: (m) => pickedMode = m,
              orchestratorExecutor: null,
              onSelectOrchestratorExecutor: (e) => pickedExec = e,
              onSelected: (_) {},
            ),
          ),
        ),
      ),
    );

    // Open popover and verify modes bar + orchestrator executor section appear.
    await tester.tap(find.text('Orchestrator'));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('model_modes_bar')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('orchestrator_executor_section')),
      findsOneWidget,
    );

    // Tapping a mode preset invokes onSelectModelMode.
    await tester.tap(find.byKey(const ValueKey('model_mode_fast')));
    await tester.pumpAndSettle();
    expect(pickedMode?.id, 'fast');

    // Reopen and pick an executor model.
    await tester.tap(find.text('Orchestrator'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byKey(const ValueKey('orchestrator_executor_section')),
        matching: find.text('Gemini 4 Helium (Low)'),
      ),
    );
    await tester.pumpAndSettle();
    expect(pickedExec?.id, 'MODEL_HELIUM_LOW');

    // Locked picker displays lock icon and ignores taps.
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAgyTheme(
          seedColor: Colors.blue,
          brightness: Brightness.dark,
        ),
        home: Scaffold(
          body: Align(
            alignment: Alignment.bottomLeft,
            child: ModelPickerButton(
              models: models,
              selected: models.first,
              quotaGroups: const [],
              lockReason: 'Locked by workspace policy',
              lockedModelLabel: 'Policy Model',
              onSelected: (_) {},
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.byIcon(Symbols.lock_rounded), findsOneWidget);
    expect(find.text('Policy Model'), findsOneWidget);
    await tester.tap(find.text('Policy Model'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('model_modes_bar')), findsNothing);
  });
}
