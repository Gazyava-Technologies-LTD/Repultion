import 'dart:async';

import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/model_picker_popover.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _TestController extends HermeticTestController {
  _TestController({required super.backend, super.quotaNow});

  void setDebugPersistClientSettings(
    Future<ClientSettings> Function(ClientSettings, ClientSettings)? persist,
  ) {
    settingsController.debugPersistClientSettings = persist;
  }

  void setActiveCascadeId(String? id) {
    conversationState.activeCascadeId = id;
  }

  void resetPreferencesProfile() {
    serverPreferences.resetProfile();
  }
}

class _QuotaModelsBackend extends FakeNativeBackend {
  _QuotaModelsBackend({
    super.initialSettings,
    this.embeddedModels = const [],
    this.models = const [],
    this.workspaces = const [],
    this.quotaGroups = const [],
    this.failPermissionUpdate = false,
  }) : super(
         serverState: 'running',
         nativeLoaded: false,
         supportsEventWakeup: true,
       );

  List<Map<String, dynamic>> embeddedModels;
  List<Map<String, dynamic>> models;
  List<Map<String, dynamic>> workspaces;
  List<Map<String, dynamic>> quotaGroups;
  bool failPermissionUpdate;
  bool failNextSlash = false;
  bool holdPermissionUpdates = false;
  String? holdSlashForModel;
  List<Map<String, dynamic>> slashCommandsOverride = const [
    {'name': 'plan', 'description': 'Create a plan'},
  ];
  final heldReplies = <({String method, String requestId, Map<String, dynamic> body})>[];
  final calls = <({String method, Map<String, dynamic> body})>[];

  void releaseHeld(int index, {bool ok = true, Map<String, dynamic>? data, String? error}) {
    final entry = heldReplies[index];
    enqueueEvent(
      CoreEvent.fromJson({
        'type': 'rpcResult',
        'requestId': entry.requestId,
        'ok': ok,
        if (ok) 'data': data ?? const {} else 'error': error ?? 'failed',
      }),
    );
  }

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    calls.add((method: method, body: body));
    var ok = true;
    String? error;
    Map<String, dynamic> data = const {};
    switch (method) {
      case 'GetAuthStatus':
        data = {
          'authResult': {'hasValidAuth': true},
        };
      case 'GetUserStatus':
        data = {
          'userStatus': {
            'email': 'audit@example.com',
            if (embeddedModels.isNotEmpty)
              'cascadeModelConfigData': {'clientModelConfigs': embeddedModels},
          },
        };
      case 'GetCascadeModelConfigData':
        data = {'clientModelConfigs': models};
      case 'GetWorkspaceInfos':
        data = {'workspaceInfos': workspaces};
      case 'RetrieveUserQuotaSummary':
        data = {'groups': quotaGroups};
      case 'GetPermissionSettings':
        data = {'globalPreset': 'AGENT_PERMISSION_PRESET_AUTO'};
      case 'UpdatePermissionSettings':
        if (holdPermissionUpdates) {
          heldReplies.add((method: method, requestId: requestId, body: body));
          return;
        }
        if (failPermissionUpdate) {
          ok = false;
          error = 'server denied preset update';
        }
      case 'GetSlashCommands':
        final requestedModel =
            ((body['cascadeConfig'] as Map?)?['plannerConfig']
                as Map?)?['requestedModel'] as Map?;
        if (holdSlashForModel != null &&
            requestedModel?['model'] == holdSlashForModel) {
          heldReplies.add((method: method, requestId: requestId, body: body));
          return;
        }
        if (failNextSlash) {
          failNextSlash = false;
          ok = false;
          error = 'slash unavailable';
        } else {
          data = {'commands': slashCommandsOverride};
        }
      default:
        data = const {};
    }
    enqueueEvent(
      CoreEvent.fromJson({
        'type': 'rpcResult',
        'requestId': requestId,
        'ok': ok,
        if (ok) 'data': data else 'error': error,
      }),
    );
  }
}

Map<String, dynamic> _modelJson(
  String id,
  String label, {
  bool recommended = false,
  bool disabled = false,
  Map<String, dynamic>? quotaInfo,
}) => {
  'modelId': id,
  'label': label,
  'modelOrAlias': {'model': 'MODEL_${id.toUpperCase().replaceAll('-', '_')}'},
  'isRecommended': recommended,
  'disabled': disabled,
  'quotaInfo': ?quotaInfo,
};

void main() {
  testWidgets('bucket with future reset and no fraction counts as exhausted', (
    tester,
  ) async {
    final now = DateTime.utc(2026, 12, 23, 9, 0);
    final futureReset = now.add(const Duration(hours: 1));
    final pastReset = now.subtract(const Duration(hours: 1));

    // AC-9: proto3 JSON omits zero scalars; active bucket with future resetTime
    // and omitted remainingFraction must parse as 0.0, while expired/non-numeric
    // entries are still dropped.
    final snapshot = AccountQuotaSnapshot.fromJson({
      'groups': [
        {
          'displayName': 'Gemini',
          'buckets': [
            {'window': '5h', 'resetTime': futureReset.toIso8601String()},
            {'window': 'weekly', 'resetTime': pastReset.toIso8601String()},
            {
              'window': '5h',
              'remainingFraction': 'unknown',
              'resetTime': futureReset.toIso8601String(),
            },
          ],
        },
      ],
    }, fetchedAt: now);

    expect(snapshot.groups.single.buckets, hasLength(1));
    expect(snapshot.groups.single.buckets.single.window, '5h');
    expect(snapshot.groups.single.buckets.single.remainingFraction, 0.0);

    // Exhausted reply replaces a previous non-zero cached balance instead of
    // keeping stale 60% quota.
    final backend = _QuotaModelsBackend(
      quotaGroups: [
        {
          'displayName': 'Gemini',
          'buckets': [
            {
              'window': '5h',
              'remainingFraction': 0.6,
              'resetTime': futureReset.toIso8601String(),
            },
          ],
        },
      ],
    );
    final ctrl = _TestController(backend: backend, quotaNow: () => now);
    addTearDown(ctrl.dispose);
    await tester.runAsync(() async {
      await ctrl.initialize();
      await pumpUntil(() => ctrl.quotaGroups.isNotEmpty);
      expect(
        ctrl.quotaGroups.single.buckets.single.remainingFraction,
        closeTo(0.6, 0.001),
      );

      backend.quotaGroups = [
        {
          'displayName': 'Gemini',
          'buckets': [
            {'window': '5h', 'resetTime': futureReset.toIso8601String()},
          ],
        },
      ];
      await ctrl.refreshQuota(forceRefresh: true);
    });
    expect(ctrl.quotaGroups.single.buckets.single.remainingFraction, 0.0);

    // UC-17: ModelOption with quotaInfo and omitted remainingFraction -> 0.0;
    // ModelOption without quotaInfo -> null (shown as "—", never "100% left").
    final exhaustedModel = ModelOption.fromJson(
      _modelJson(
        'exhausted',
        'Gemini Exhausted',
        quotaInfo: {'resetTime': futureReset.toIso8601String()},
      ),
      now: now,
    );
    final unknownModel = ModelOption.fromJson(
      _modelJson('unknown', 'Claude Unknown'),
      now: now,
    );
    final emptyQuotaModel = ModelOption.fromJson(
      _modelJson('empty-quota', 'Empty Quota', quotaInfo: const {}),
      now: now,
    );
    final expiredQuotaModel = ModelOption.fromJson(
      _modelJson(
        'expired-quota',
        'Expired Quota',
        quotaInfo: {'resetTime': pastReset.toIso8601String()},
      ),
      now: now,
    );
    final mapFutureQuotaModel = ModelOption.fromJson(
      _modelJson(
        'map-future',
        'Map Future Quota',
        quotaInfo: {
          'resetTime': {'seconds': futureReset.millisecondsSinceEpoch ~/ 1000},
        },
      ),
      now: now,
    );
    final mapPastQuotaModel = ModelOption.fromJson(
      _modelJson(
        'map-past',
        'Map Past Quota',
        quotaInfo: {
          'resetTime': {'seconds': pastReset.millisecondsSinceEpoch ~/ 1000},
        },
      ),
      now: now,
    );
    expect(exhaustedModel.quotaRemainingFraction, 0.0);
    expect(unknownModel.quotaRemainingFraction, isNull);
    expect(emptyQuotaModel.quotaRemainingFraction, isNull);
    expect(expiredQuotaModel.quotaRemainingFraction, isNull);
    expect(mapFutureQuotaModel.quotaRemainingFraction, 0.0);
    expect(
      mapFutureQuotaModel.quotaResetTime,
      futureReset.toUtc().toIso8601String(),
    );
    expect(mapPastQuotaModel.quotaRemainingFraction, isNull);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAgyTheme(
          brightness: Brightness.light,
          seedColor: const Color(kAgyDefaultSeedArgb),
        ),
        home: Scaffold(
          body: Center(
            child: ModelPickerButton(
              models: [exhaustedModel, unknownModel],
              selected: exhaustedModel,
              quotaGroups: const [],
              onSelected: (_) {},
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.byType(ModelPickerButton));
    await tester.pumpAndSettle();
    await tester.tap(find.text('View Usage'));
    await tester.pumpAndSettle();

    expect(find.text('0% left'), findsOneWidget);
    expect(find.text('—'), findsOneWidget);
    expect(find.text('100% left'), findsNothing);
  });

  test('disabled saved model falls back to recommended', () async {
    final backend = _QuotaModelsBackend(
      initialSettings: const ClientSettings(
        autoStartServer: false,
        selectedModel: 'legacy-model',
      ),
      models: [
        _modelJson('legacy-model', 'Legacy Model', disabled: true),
        _modelJson('recommended-model', 'Recommended Model', recommended: true),
        _modelJson('other-model', 'Other Model'),
      ],
    );
    final ctrl = createHermeticController(backend: backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await pumpUntil(() => ctrl.models.isNotEmpty);

    expect(ctrl.selectedModelOption?.id, 'recommended-model');

    final groups = ModelFamilyGroup.fromModels([
      ModelOption.fromJson(
        _modelJson('fam-low', 'Family (Low)', disabled: true),
      ),
      ModelOption.fromJson(
        _modelJson('fam-xhigh', 'Family (XHigh)', disabled: false),
      ),
    ]);
    expect(groups.single.defaultVariant.id, 'fam-xhigh');
  });

  test('failed global preset save restores previous values', () async {
    final backend = _QuotaModelsBackend(failPermissionUpdate: true);
    final ctrl = createHermeticController(backend: backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await pumpUntil(
      () => backend.calls.any((c) => c.method == 'GetPermissionSettings'),
    );

    await ctrl.setPermissionPreset(
      'AGENT_PERMISSION_PRESET_REVIEW',
      saveAsGlobal: false,
    );
    expect(ctrl.globalPermissionPreset, 'AGENT_PERMISSION_PRESET_AUTO');
    expect(ctrl.effectivePermissionPreset, 'AGENT_PERMISSION_PRESET_REVIEW');

    await ctrl.setPermissionPreset(
      'AGENT_PERMISSION_PRESET_TURBO',
      saveAsGlobal: true,
    );

    expect(ctrl.globalPermissionPreset, 'AGENT_PERMISSION_PRESET_AUTO');
    expect(ctrl.effectivePermissionPreset, 'AGENT_PERMISSION_PRESET_REVIEW');
    expect(ctrl.lastError, isNotNull);
    expect(ctrl.lastError!.toLowerCase(), contains('permission preset'));
  });

  test(
    'slash commands refresh on planner and execution mode change, not on unchanged model',
    () async {
      final startupModels = [
        _modelJson('model-rec', 'Model Recommended', recommended: true),
        _modelJson('model-alt', 'Model Alt'),
      ];
      final backend = _QuotaModelsBackend(
        initialSettings: const ClientSettings(
          autoStartServer: false,
          plannerMode: 'planning',
          executionMode: 'local',
        ),
        embeddedModels: startupModels,
        models: startupModels,
        workspaces: [
          {'workspaceUri': 'file:///tmp/audit-ws'},
        ],
      );
      final ctrl = _TestController(backend: backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      await pumpUntil(
        () =>
            ctrl.models.isNotEmpty &&
            ctrl.trackedWorkspaces.isNotEmpty &&
            backend.calls.any((c) => c.method == 'GetSlashCommands'),
      );
      // Let any duplicate startup RPCs triggered in the same connect cycle run.
      await Future<void>.delayed(const Duration(milliseconds: 50));

      List<Map<String, dynamic>> slashCalls() => backend.calls
          .where((c) => c.method == 'GetSlashCommands')
          .map((c) => c.body)
          .toList();

      expect(slashCalls(), hasLength(lessThanOrEqualTo(1)));
      final baselineCount = slashCalls().length;

      // Selecting the already-active recommended model when selectedModel is
      // unset must not send an extra GetSlashCommands RPC.
      ctrl.selectModel(ctrl.models.first);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(slashCalls(), hasLength(baselineCount));

      // Enabling useAiCredits must refresh GetSlashCommands with useAiCredits=true,
      // conversationHistoryConfig, customAgentSpec, and without legacy conversational.
      await ctrl.updateGeminiUserSettings(
        ctrl.geminiUserSettings.copyWith(useAiCredits: true),
      );
      await pumpUntil(() => slashCalls().length == baselineCount + 1);
      final cascadeConfig = slashCalls().last['cascadeConfig'] as Map;
      final plannerConfig = cascadeConfig['plannerConfig'] as Map;
      expect(plannerConfig.containsKey('conversational'), isFalse);
      expect(plannerConfig['useAiCredits'], isTrue);
      expect(cascadeConfig['conversationHistoryConfig'], isEmpty);
      expect(slashCalls().last['customAgentSpec'], {
        'builtinAgent': {
          'defaultAgent': {
            'isGoogle': false,
            'isInteractive': true,
            'surface': 'AGENT_SURFACE_HUB',
          },
        },
      });

      // Changing execution mode must refresh GetSlashCommands (cloud omits toolConfig).
      ctrl.setExecutionMode('cloud');
      await pumpUntil(() => slashCalls().length == baselineCount + 2);
      final cloudPlanner =
          (slashCalls().last['cascadeConfig'] as Map)['plannerConfig'] as Map;
      expect(cloudPlanner.containsKey('toolConfig'), isFalse);

      // Switching to a different model refreshes once.
      ctrl.selectModel(ctrl.models.last);
      await pumpUntil(() => slashCalls().length == baselineCount + 3);
      final altPlanner =
          (slashCalls().last['cascadeConfig'] as Map)['plannerConfig'] as Map;
      expect(altPlanner['requestedModel'], {'model': 'MODEL_MODEL_ALT'});

      // Failed persistence rollback refreshes slash commands back to the active model.
      final writeDone = Completer<void>();
      ctrl.setDebugPersistClientSettings((before, next) async {
        await Future<void>.delayed(Duration.zero);
        writeDone.complete();
        throw StateError('disk full');
      });
      addTearDown(() => ctrl.setDebugPersistClientSettings(null));
      ctrl.selectModel(ctrl.models.first);
      await writeDone.future;
      await pumpUntil(() => slashCalls().length == baselineCount + 5);
      final rolledBackPlanner =
          (slashCalls().last['cascadeConfig'] as Map)['plannerConfig'] as Map;
      expect(rolledBackPlanner['requestedModel'], {'model': 'MODEL_MODEL_ALT'});
    },
  );

  test(
    'quota bucket drops resetTime equal to now or invalid resetTime without fraction',
    () {
      final now = DateTime.utc(2026, 12, 23, 9, 0);
      final snapshot = AccountQuotaSnapshot.fromJson({
        'groups': [
          {
            'displayName': 'Gemini',
            'buckets': [
              {'window': '5h', 'resetTime': now.toIso8601String()},
              {'window': 'weekly', 'resetTime': 'not-a-timestamp'},
            ],
          },
        ],
      }, fetchedAt: now);

      expect(snapshot.groups.single.buckets, isEmpty);
    },
  );

  test('defaultVariant falls back to variants.first when all are disabled', () {
    final groups = ModelFamilyGroup.fromModels([
      ModelOption.fromJson(
        _modelJson('fam-low', 'Family (Low)', disabled: true),
      ),
      ModelOption.fromJson(
        _modelJson('fam-high', 'Family (High)', disabled: true),
      ),
    ]);
    expect(groups.single.defaultVariant.id, 'fam-low');
  });

  test(
    'returning to cached slash config A cancels in-flight B and retries after error',
    () async {
      final models = [
        _modelJson('model-a', 'Model A', recommended: true),
        _modelJson('model-b', 'Model B'),
      ];
      final backend = _QuotaModelsBackend(models: models);
      final ctrl = _TestController(backend: backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      await pumpUntil(
        () =>
            ctrl.models.isNotEmpty &&
            ctrl.slashCommands.map((c) => c.name).contains('/plan'),
      );

      // Hold B while switching A -> B -> A.
      backend.holdSlashForModel = 'MODEL_MODEL_B';
      ctrl.selectModel(ctrl.models.last);
      await pumpUntil(() => backend.heldReplies.length == 1);

      ctrl.selectModel(ctrl.models.first);
      await Future<void>.delayed(const Duration(milliseconds: 20));

      backend.releaseHeld(
        0,
        data: {
          'commands': [
            {'name': 'stale-b', 'description': 'Should be discarded'},
          ],
        },
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(ctrl.slashCommands.map((c) => c.name), ['/plan']);

      // Retry after a failed GetSlashCommands request for B.
      backend.holdSlashForModel = null;
      backend.failNextSlash = true;
      final beforeCalls =
          backend.calls.where((c) => c.method == 'GetSlashCommands').length;
      ctrl.selectModel(ctrl.models.last);
      await pumpUntil(
        () =>
            backend.calls.where((c) => c.method == 'GetSlashCommands').length ==
            beforeCalls + 1,
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));

      backend.slashCommandsOverride = [
        {'name': 'model-b-cmd', 'description': 'Recovered B command'},
      ];
      await ctrl.refreshSlashCommands();
      expect(ctrl.slashCommands.map((c) => c.name), ['/model-b-cmd']);
    },
  );

  test(
    'overlapping failed global preset saves roll back to confirmed baseline and ignore switched chats or resetProfile',
    () async {
      final backend = _QuotaModelsBackend()..holdPermissionUpdates = true;
      final ctrl = _TestController(backend: backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      await pumpUntil(
        () => backend.calls.any((c) => c.method == 'GetPermissionSettings'),
      );

      ctrl.setActiveCascadeId('chat-1');
      await ctrl.setPermissionPreset(
        'AGENT_PERMISSION_PRESET_REVIEW',
        saveAsGlobal: false,
      );

      // Overlapping failing A then B (serialized on the wire) must restore
      // confirmed AUTO and local REVIEW without rolling back B when stale A fails.
      final saveA = ctrl.setPermissionPreset(
        'AGENT_PERMISSION_PRESET_TURBO',
        saveAsGlobal: true,
      );
      await pumpUntil(() => backend.heldReplies.length == 1);
      final saveB = ctrl.setPermissionPreset(
        'AGENT_PERMISSION_PRESET_MANUAL',
        saveAsGlobal: true,
      );

      backend.releaseHeld(0, ok: false, error: 'A failed');
      await saveA;
      await pumpUntil(() => backend.heldReplies.length == 2);
      backend.releaseHeld(1, ok: false, error: 'B failed');
      await saveB;

      expect(ctrl.globalPermissionPreset, 'AGENT_PERMISSION_PRESET_AUTO');
      expect(ctrl.effectivePermissionPreset, 'AGENT_PERMISSION_PRESET_REVIEW');

      // Switching conversation during await must not roll back the new chat's local preset.
      final saveChat1 = ctrl.setPermissionPreset(
        'AGENT_PERMISSION_PRESET_TURBO',
        saveAsGlobal: true,
      );
      await pumpUntil(() => backend.heldReplies.length == 3);
      ctrl.setActiveCascadeId('chat-2');
      await ctrl.setPermissionPreset(
        'AGENT_PERMISSION_PRESET_TURBO',
        saveAsGlobal: false,
      );
      backend.releaseHeld(2, ok: false, error: 'chat-1 failed');
      await saveChat1;

      expect(ctrl.globalPermissionPreset, 'AGENT_PERMISSION_PRESET_AUTO');
      expect(ctrl.effectivePermissionPreset, 'AGENT_PERMISSION_PRESET_TURBO');

      // resetProfile() must invalidate an in-flight failed global save.
      final saveBeforeReset = ctrl.setPermissionPreset(
        'AGENT_PERMISSION_PRESET_MANUAL',
        saveAsGlobal: true,
      );
      await pumpUntil(() => backend.heldReplies.length == 4);
      ctrl.resetPreferencesProfile();
      backend.releaseHeld(3, ok: false, error: 'old profile failed');
      await saveBeforeReset;

      expect(ctrl.globalPermissionPreset, 'AGENT_PERMISSION_PRESET_AUTO');
      expect(ctrl.effectivePermissionPreset, 'AGENT_PERMISSION_PRESET_AUTO');
    },
  );

  test(
    'QuotaBucketInfo normalizes AICode window labels and falls back to bucketId/displayName only',
    () {
      expect(
        const QuotaBucketInfo(
          bucketId: 'b1',
          window: '5 hours',
          displayName: 'Short limit',
          remainingFraction: 0.8,
        ).canonicalWindow,
        '5h',
      );
      expect(
        const QuotaBucketInfo(
          bucketId: 'b2',
          window: '7 days',
          displayName: 'Long limit',
          remainingFraction: 0.9,
        ).canonicalWindow,
        'weekly',
      );
      expect(
        const QuotaBucketInfo(
          bucketId: 'gemini-5h',
          window: '',
          displayName: 'Five Hour Limit Remaining',
          remainingFraction: 0.5,
        ).canonicalWindow,
        '5h',
      );
      expect(
        const QuotaBucketInfo(
          bucketId: 'gemini-weekly',
          window: '',
          displayName: 'Weekly Limit Remaining',
          remainingFraction: 0.7,
          description: 'You have hit your 5-hour limit.',
        ).canonicalWindow,
        'weekly',
      );
      expect(
        const QuotaBucketInfo(
          bucketId: 'daily-cap',
          window: '24h',
          displayName: 'Daily limit',
          remainingFraction: 0.4,
          description: 'Refreshes on a 5-hour or weekly basis.',
        ).canonicalWindow,
        '',
      );
    },
  );

  test('AccountQuotaSnapshot parses top-level buckets and summary wrapper', () {
    final now = DateTime.utc(2026, 12, 28, 12, 0);
    final snapshot = AccountQuotaSnapshot.fromJson({
      'summary': {
        'response': {
          'buckets': [
            {
              'bucketId': 'gemini-5h',
              'window': '5-hour',
              'displayName': 'Five Hour Limit Remaining',
              'remainingFraction': 0.65,
              'resetTime': now.add(const Duration(hours: 2)).toIso8601String(),
            },
            {
              'bucketId': 'gemini-weekly',
              'window': '7d',
              'displayName': 'Weekly Limit Remaining',
              'remainingFraction': 0.9,
              'resetTime': now.add(const Duration(days: 5)).toIso8601String(),
            },
          ],
        },
      },
    }, fetchedAt: now);

    expect(snapshot.groups, hasLength(1));
    expect(snapshot.groups.single.buckets, hasLength(2));
    expect(
      snapshot.groups.single.buckets.map((b) => b.canonicalWindow),
      ['5h', 'weekly'],
    );
    expect(
      snapshot.groups.single.buckets.map((b) => b.shortWindowLabel),
      ['5h limit', 'Weekly limit'],
    );
  });
}
