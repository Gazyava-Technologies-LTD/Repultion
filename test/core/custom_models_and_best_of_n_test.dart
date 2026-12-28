import 'dart:io';

import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/model_picker_popover.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _CustomBattleBackend extends FakeNativeBackend {
  _CustomBattleBackend()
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
              'label': 'Claude Opus 4.5',
              'modelId': 'MODEL_CLAUDE_OPUS',
              'modelOrAlias': {'model': 'MODEL_CLAUDE_OPUS'},
            },
          ],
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
      case 'StartBattleMode':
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

class _CustomTestCtrl extends HermeticTestController {
  _CustomTestCtrl({required super.backend});

  Future<void> flushPrefs() => settingsController.flushUiPreferences();
}

void main() {
  Future<void> flush() async {
    for (var i = 0; i < 6; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  test('custom models persist in ui_preferences.json, edit/remove cleanly, and send customModelInfoOverride', () async {
    final tmpDir = await Directory.systemTemp.createTemp('agy_custom_models_');
    addTearDown(() async {
      if (tmpDir.existsSync()) await tmpDir.delete(recursive: true);
    });

    final backend = _CustomBattleBackend();
    final ctrl = _CustomTestCtrl(backend: backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize(dataDir: tmpDir.path);
    await ctrl.refreshModels();
    await ctrl.selectConversation('conv-custom');
    await flush();

    // Add a custom model and select it in the active conversation.
    ctrl.saveCustomModel(
      const CustomModelConfig(
        label: 'My Experimental',
        modelName: 'gemini-exp-custom',
        baseModelId: 'MODEL_NEON_HIGH',
      ),
    );
    await ctrl.flushPrefs();

    expect(ctrl.customModels, hasLength(1));
    final customOpt = ctrl.activeModels.firstWhere((m) => m.isCustom);
    expect(customOpt.label, 'My Experimental');
    expect(customOpt.tagTitle, 'Custom');

    ctrl.selectModel(customOpt);
    expect(ctrl.selectedModelOption?.id, 'custom:My Experimental');

    backend.calls.clear();
    await ctrl.sendMessage('Test custom model');
    final send = backend.calls.firstWhere(
      (c) => c.method == 'SendUserCascadeMessage',
    );
    final planner =
        (send.body['cascadeConfig'] as Map)['plannerConfig'] as Map;
    expect(planner['planModel'], 'MODEL_NEON_HIGH');
    expect(planner['modelName'], 'gemini-exp-custom');
    expect(planner['customModelInfoOverride'], {
      'displayName': 'My Experimental',
      'chatModelName': 'gemini-exp-custom',
      'modelName': 'gemini-exp-custom',
      'modelId': 'MODEL_NEON_HIGH',
    });

    // Rename/edit custom model -> conversation selection updates automatically.
    ctrl.saveCustomModel(
      const CustomModelConfig(
        label: 'My Experimental v2',
        modelName: 'gemini-exp-v2',
        baseModelId: 'MODEL_NEON_HIGH',
      ),
      oldLabel: 'My Experimental',
    );
    await ctrl.flushPrefs();
    expect(ctrl.selectedModelOption?.label, 'My Experimental v2');

    // Reloading in a fresh controller restores persisted custom models from ui_preferences.json.
    final ctrl2 = _CustomTestCtrl(backend: _CustomBattleBackend());
    addTearDown(ctrl2.dispose);
    await ctrl2.initialize(dataDir: tmpDir.path);
    expect(ctrl2.customModels, hasLength(1));
    expect(ctrl2.customModels.single.label, 'My Experimental v2');
    expect(ctrl2.customModels.single.modelName, 'gemini-exp-v2');

    // Removing the custom model cleans up the conversation's selection.
    ctrl.removeCustomModel('My Experimental v2');
    await ctrl.flushPrefs();
    expect(ctrl.customModels, isEmpty);
    expect(ctrl.selectedModelOption?.id, 'MODEL_NEON_HIGH');
  });

  test('Best of N dispatches StartBattleMode with selected models and per-model requests', () async {
    final backend = _CustomBattleBackend();
    final ctrl = HermeticTestController(backend: backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.refreshModels();
    await ctrl.selectConversation('battle-1');
    await flush();

    ctrl.setBestOfNEnabled(true);
    expect(ctrl.activeBestOfNEnabled, isTrue);
    expect(ctrl.activeBestOfNModels, hasLength(2));

    final opus = ctrl.models.firstWhere((m) => m.id == 'MODEL_CLAUDE_OPUS');
    ctrl.toggleBestOfNModel(opus);
    expect(ctrl.activeBestOfNModels, hasLength(3));

    backend.calls.clear();
    await ctrl.sendMessage('Compare solutions');

    final battle = backend.calls.firstWhere(
      (c) => c.method == 'StartBattleMode',
    );
    expect(battle.body['numForks'], 3);
    expect(battle.body['models'], [
      {'model': 'MODEL_NEON_HIGH'},
      {'model': 'MODEL_HELIUM_LOW'},
      {'model': 'MODEL_CLAUDE_OPUS'},
    ]);
    expect(battle.body['requests'], hasLength(3));
    expect(
      backend.calls.where((c) => c.method == 'SendUserCascadeMessage'),
      isEmpty,
    );
  });

  testWidgets('ModelPickerButton toggles Best of N and selects multiple models without closing', (
    tester,
  ) async {
    final models = [
      const ModelOption(
        label: 'Model Alpha',
        id: 'MODEL_ALPHA',
        modelEnum: 'MODEL_ALPHA',
      ),
      const ModelOption(
        label: 'Model Beta',
        id: 'MODEL_BETA',
        modelEnum: 'MODEL_BETA',
      ),
    ];
    var bestOfN = false;
    final picked = <ModelOption>[models.first, models.last];

    await tester.pumpWidget(
      StatefulBuilder(
        builder: (context, setState) => MaterialApp(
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
                showBestOfNToggle: true,
                bestOfNEnabled: bestOfN,
                bestOfNModels: picked,
                onToggleBestOfN: (v) => setState(() => bestOfN = v),
                onToggleBestOfNModel: (m) => setState(() {
                  if (picked.any((x) => x.id == m.id)) {
                    if (picked.length > 1) picked.removeWhere((x) => x.id == m.id);
                  } else {
                    picked.add(m);
                  }
                }),
                onSelected: (_) {},
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Model Alpha'));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('best_of_n_toggle')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('best_of_n_toggle')));
    await tester.pumpAndSettle();
    expect(bestOfN, isTrue);

    // Popover stays open while toggling models in Best of N mode.
    await tester.tap(find.text('Model Beta'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('best_of_n_toggle')), findsOneWidget);
    expect(picked, hasLength(1));

    // By default (showBestOfNToggle=false, bestOfNEnabled=false), the Best of N
    // toggle stays hidden inside the picker just like official Antigravity 2.0.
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
              bestOfNEnabled: false,
              bestOfNModels: picked,
              onToggleBestOfN: (_) {},
              onToggleBestOfNModel: (_) {},
              onSelected: (_) {},
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Model Alpha'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('best_of_n_toggle')), findsNothing);
  });
}
