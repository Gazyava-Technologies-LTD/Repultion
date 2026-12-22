import 'dart:async';

import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _ProfileBackend extends FakeNativeBackend {
  _ProfileBackend({super.initialSettings, super.nativeLoaded})
    : super(serverState: 'running');

  String? startedProfile;
  int pollCalls = 0;
  bool holdRpcs = false;
  final List<CoreEvent> events = [];

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    if (holdRpcs) return;
    super.rpcAsync(requestId, service, method, body);
  }

  @override
  void startServerAsync({
    String? binaryPath,
    String? appDataDir,
    String? profileId,
    bool isolated = false,
  }) {
    super.startServerAsync(
      binaryPath: binaryPath,
      appDataDir: appDataDir,
      profileId: profileId,
      isolated: isolated,
    );
    startedProfile = profileId;
  }

  @override
  ServerStatus stopServer() {
    serverState = 'stopped';
    return const ServerStatus(state: 'stopped');
  }

  @override
  List<CoreEvent> pollEvents() {
    pollCalls++;
    final results = [...super.pollEvents(), ...events];
    events.clear();
    return results;
  }
}

class _Controller extends HermeticTestController {
  _Controller(_ProfileBackend backend) : super(backend: backend);

  List<Map<String, dynamic>> projectRows = [];
  Completer<Map<String, dynamic>>? cancelResponse;
  Completer<Map<String, dynamic>>? permissionResponse;
  Completer<Map<String, dynamic>>? environmentsResponse;
  Map<String, dynamic> permissionData = {};
  Map<String, dynamic> environmentsData = {};
  final List<String> rpcCalls = [];
  bool failProjects = false;

  @override
  Future<void> checkBackendUpdates({bool silent = false}) async {}

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    rpcCalls.add(method);
    switch (method) {
      case 'CancelLogin':
        return cancelResponse == null ? {} : await cancelResponse!.future;
      case 'GetPermissionSettings':
        return permissionResponse == null
            ? permissionData
            : await permissionResponse!.future;
      case 'ListEnvironments':
        return environmentsResponse == null
            ? environmentsData
            : await environmentsResponse!.future;
      case 'ListProjects':
        if (failProjects) throw StateError('Projects unavailable');
        return {
          'projectIds': body.isEmpty
              ? projectRows.map((row) => row['id']).toList()
              : [],
        };
      case 'ReadProjects':
        return {'projects': projectRows};
      case 'CreateProject':
        return {'id': 'new'};
      case 'DeleteProject':
        projectRows.removeWhere((row) => row['id'] == body['id']);
        return {};
      default:
        return {};
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const pending = AccountProfile(
    id: 'pending',
    appDataDir: 'antigravity',
    isolated: true,
  );

  _Controller create(_ProfileBackend backend) {
    final controller = _Controller(backend);
    addTearDown(controller.dispose);
    return controller;
  }

  test('canceling isolated login actually starts the default server', () async {
    final backend = _ProfileBackend(
      initialSettings: const ClientSettings(
        activeAccountId: 'pending',
        accounts: [pending],
      ),
    );
    final controller = create(backend);
    await controller.initialize();

    await controller.cancelLogin();

    expect(controller.activeAccount.id, 'default');
    expect(backend.startedProfile, 'default');
    expect(backend.startServerCalls, 1);
  });

  test(
    'a pending cancel cannot remove the currently selected profile',
    () async {
      const other = AccountProfile(
        id: 'other',
        appDataDir: 'antigravity',
        isolated: true,
        email: 'b@example.com',
      );
      final backend = _ProfileBackend(
        initialSettings: const ClientSettings(
          activeAccountId: 'pending',
          accounts: [pending, other],
        ),
      );
      final controller = create(backend);
      await controller.initialize();
      controller.cancelResponse = Completer<Map<String, dynamic>>();
      final cancel = controller.cancelLogin();

      await controller.switchAccount('other');
      controller.cancelResponse!.complete({});
      await cancel;

      expect(controller.activeAccount.id, 'other');
      expect(backend.startedProfile, 'other');
      expect(controller.settings.accounts, contains(other));
    },
  );

  Map<String, dynamic> project(String id, String path) => {
    'id': id,
    'name': 'demo',
    'projectResources': {
      'resources': [
        {'folderUri': path},
      ],
    },
    'updatedAt': id == 'old' ? '2026-01-03T10:00:00Z' : '2026-01-02T10:00:00Z',
  };

  test(
    'creating a project matches ID and workspace when basenames collide',
    () async {
      final controller = create(_ProfileBackend());
      controller.projectRows = [
        project('old', 'file:///a/demo'),
        project('existing', 'file:///b/demo'),
        project('new', 'file:///b/demo'),
      ];
      await controller.initialize();

      await controller.createProjectFromFolder('file:///b/demo');

      expect(controller.draftProject?.id, 'new');
      expect(controller.settings.activeWorkspaceUri, 'file:///b/demo');
    },
  );

  test(
    'empty successful snapshots clear projects while failures preserve them',
    () async {
      final controller = create(_ProfileBackend());
      controller.projectRows = [project('old', 'file:///a/demo')];
      await controller.initialize();
      await controller.refreshConversations();
      expect(controller.visibleProjects.single.id, 'old');

      controller.failProjects = true;
      await controller.refreshConversations();
      expect(controller.visibleProjects.single.id, 'old');

      controller.failProjects = false;
      controller.projectRows.clear();
      await controller.refreshConversations();
      expect(controller.visibleProjects, isEmpty);
    },
  );

  test(
    'switchAccount clears globalPermissionPreset, cloudEnvironments, and ignores stale RPCs',
    () async {
      const second = AccountProfile(
        id: 'second',
        appDataDir: 'antigravity',
        isolated: true,
        email: 'second@example.com',
      );
      final backend = _ProfileBackend(
        initialSettings: const ClientSettings(
          activeAccountId: 'default',
          accounts: [second],
        ),
      );
      final controller = create(backend);
      controller.permissionData = {
        'globalPreset': 'AGENT_PERMISSION_PRESET_TURBO',
      };
      controller.environmentsData = {
        'environments': [
          {
            'capsule': {'capsuleId': 'cap-1'},
            'isDefault': true,
          },
        ],
      };
      await controller.initialize();
      await controller.refreshServerSettings();
      await controller.refreshCloudEnvironments();
      expect(
        controller.effectivePermissionPreset,
        'AGENT_PERMISSION_PRESET_TURBO',
      );
      expect(controller.cloudEnvironments.map((e) => e.capsuleId), ['cap-1']);

      await controller.setPermissionPreset(
        'AGENT_PERMISSION_PRESET_TURBO',
        saveAsGlobal: true,
      );
      final staleEnvs = Completer<Map<String, dynamic>>();
      final stalePerms = Completer<Map<String, dynamic>>();
      controller.environmentsResponse = staleEnvs;
      controller.permissionResponse = stalePerms;
      final staleSettings = controller.refreshServerSettings();
      final staleCloud = controller.refreshCloudEnvironments();

      controller.environmentsResponse = null;
      controller.permissionResponse = null;
      controller.permissionData = {};
      controller.environmentsData = {};

      await controller.switchAccount('second');

      expect(controller.activeAccount.id, 'second');
      expect(
        controller.effectivePermissionPreset,
        'AGENT_PERMISSION_PRESET_AUTO',
      );
      expect(controller.permissionSettingsRaw, isEmpty);
      expect(controller.cloudEnvironments, isEmpty);
      expect(controller.cloudUnavailableReason, isNull);

      stalePerms.complete({'globalPreset': 'AGENT_PERMISSION_PRESET_TURBO'});
      staleEnvs.complete({
        'environments': [
          {
            'capsule': {'capsuleId': 'cap-stale'},
          },
        ],
      });
      await Future.wait([staleSettings, staleCloud]);

      expect(
        controller.effectivePermissionPreset,
        'AGENT_PERMISSION_PRESET_AUTO',
      );
      expect(controller.cloudEnvironments, isEmpty);
    },
  );

  testWidgets(
    'stopServer clears activeIsRunning, cancels followup/cloud timers, and stops rapid polling',
    (tester) async {
      final backend = _ProfileBackend(nativeLoaded: false);
      final controller = _Controller(backend);
      try {
        await controller.initialize();
        backend.events.addAll([
          CoreEvent(
            type: 'streamMessage',
            raw: {
              'streamId': 'summaries_local',
              'payload': {
                'updates': {
                  'c1': {
                    'stepCount': 2,
                    'status': 'CASCADE_RUN_STATUS_RUNNING',
                    'notFullyIdle': true,
                    'isCloud': true,
                    'backgroundTaskCount': 1,
                    'hasRunningSubagents': true,
                  },
                },
              },
            },
          ),
        ]);
        await tester.pump(const Duration(milliseconds: 250));
        await controller.selectConversation('c1');
        backend.events.add(
          CoreEvent(
            type: 'streamMessage',
            raw: {
              'streamId': 'agent_state',
              'payload': {
                'update': {
                  'conversationId': 'c1',
                  'status': 'CASCADE_RUN_STATUS_RUNNING',
                  'mainTrajectoryUpdate': {'fullyIdle': false},
                },
              },
            },
          ),
        );
        await tester.pump(const Duration(milliseconds: 250));
        expect(controller.activeIsRunning, isTrue);
        expect(controller.activeGenerating, isTrue);
        expect(controller.activeIsCloud, isTrue);

        backend.pollCalls = 0;
        await tester.pump(const Duration(seconds: 1));
        expect(backend.pollCalls, greaterThanOrEqualTo(20));

        controller.stopServer();
        expect(controller.serverStatus.isRunning, isFalse);
        expect(controller.activeIsRunning, isFalse);
        expect(controller.activeGenerating, isFalse);
        expect(controller.splitIsRunning, isFalse);

        controller.rpcCalls.clear();
        backend.pollCalls = 0;
        await tester.pump(const Duration(seconds: 1));
        expect(backend.pollCalls, lessThanOrEqualTo(6));

        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(seconds: 1));
        }
        expect(controller.rpcCalls, isEmpty);

        // Restarting before summary refresh does not revive stale run flags.
        controller.environmentsResponse = Completer<Map<String, dynamic>>();
        controller.startServer();
        await tester.pump(const Duration(milliseconds: 250));
        expect(controller.activeIsRunning, isFalse);
      } finally {
        controller.dispose();
      }
    },
  );

  testWidgets(
    'server crash and pid restart in _applyServerStatus reject stranded RPCs and reset run state',
    (tester) async {
      final backend = _ProfileBackend(nativeLoaded: false);
      final controller = createHermeticController(backend: backend);
      try {
        await controller.initialize();
        await tester.pump(const Duration(milliseconds: 250));

        // Hold an RPC without emitting rpcResult so it stays in _pendingRpcs.
        backend.holdRpcs = true;
        final strandedCrash = controller.rpc('GetCascadeTrajectorySteps', {
          'cascadeId': 'a',
        });
        Object? crashError;
        unawaited(
          strandedCrash.then<void>(
            (_) {},
            onError: (Object e) => crashError = e,
          ),
        );

        backend.events.addAll([
          CoreEvent(
            type: 'streamMessage',
            raw: {
              'streamId': 'summaries_local',
              'payload': {
                'updates': {
                  'a': {
                    'stepCount': 1,
                    'status': 'CASCADE_RUN_STATUS_RUNNING',
                    'notFullyIdle': true,
                  },
                },
              },
            },
          ),
          CoreEvent(
            type: 'serverStatus',
            raw: {
              'status': {
                'state': 'error',
                'port': 0,
                'lastError': 'Server crashed',
              },
            },
          ),
        ]);
        await tester.pump(const Duration(milliseconds: 250));
        expect(crashError, isA<StateError>());
        expect(crashError.toString(), contains('Server crashed'));
        expect(controller.serverStatus.isRunning, isFalse);
        expect(controller.activeIsRunning, isFalse);

        // Recover to a running server, then simulate an external PID change.
        backend.events.add(
          CoreEvent(
            type: 'serverStatus',
            raw: {
              'status': {'state': 'running', 'port': 7671, 'pid': 1001},
            },
          ),
        );
        await tester.pump(const Duration(milliseconds: 250));
        final strandedRestart = controller.rpc('GetCascadeModelConfigData');
        Object? restartError;
        unawaited(
          strandedRestart.then<void>(
            (_) {},
            onError: (Object e) => restartError = e,
          ),
        );

        backend.events.add(
          CoreEvent(
            type: 'serverStatus',
            raw: {
              'status': {'state': 'running', 'port': 7672, 'pid': 2002},
            },
          ),
        );
        await tester.pump(const Duration(milliseconds: 250));
        expect(restartError, isA<StateError>());
        expect(restartError.toString(), contains('Server restarted'));
      } finally {
        controller.dispose();
      }
    },
  );
}
