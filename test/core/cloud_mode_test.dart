import 'dart:async';

import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/widgets/composer_popovers.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _CloudBackend extends FakeNativeBackend {
  _CloudBackend() : super(serverState: 'running');

  Object? listEnvironmentsError;
  List<Map<String, dynamic>> environments = const [];
  bool authValid = true;
  int listEnvironmentsCalls = 0;
  final List<(String method, Map<String, dynamic> body)> rpcCalls = [];
  int _cascadeSeq = 0;

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    rpcCalls.add((method, Map<String, dynamic>.from(body)));
    void respond({
      required bool ok,
      Map<String, dynamic> data = const {},
      String? error,
    }) {
      scheduleMicrotask(() {
        enqueueEvent(
          CoreEvent(
            type: 'rpcResult',
            raw: {
              'requestId': requestId,
              'ok': ok,
              if (ok) 'data': data,
              if (!ok) 'error': error ?? 'rpc failed',
            },
          ),
        );
      });
    }

    switch (method) {
      case 'GetAuthStatus':
        respond(
          ok: true,
          data: {
            'authResult': {'hasValidAuth': authValid},
          },
        );
        return;
      case 'ListEnvironments':
        listEnvironmentsCalls++;
        if (listEnvironmentsError != null) {
          respond(ok: false, error: listEnvironmentsError.toString());
          return;
        }
        respond(ok: true, data: {'environments': environments});
        return;
      case 'StartCascade':
        final id = 'cloud-conv-${++_cascadeSeq}';
        respond(ok: true, data: {'cascadeId': id});
        return;
      case 'WarmUpEnvironment':
        respond(ok: true, data: const {});
        return;
      default:
        respond(ok: true, data: const {});
        return;
    }
  }
}

Future<T> _pumpFuture<T>(WidgetTester tester, Future<T> future) async {
  T? value;
  Object? error;
  StackTrace? stack;
  var done = false;
  unawaited(
    future.then(
      (v) {
        value = v;
        done = true;
      },
      onError: (Object e, StackTrace st) {
        error = e;
        stack = st;
        done = true;
      },
    ),
  );
  for (var i = 0; i < 60 && !done; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
  if (!done) {
    throw TestFailure('Future did not complete within 3s');
  }
  if (error != null) {
    Error.throwWithStackTrace(error!, stack!);
  }
  return value as T;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('CloudEnvironmentInfo parses both Capsule and ACE providers', () {
    final capsule = CloudEnvironmentInfo.fromJson({
      'capsule': {
        'capsuleId': 'cpl-abc123',
        'tags': ['gpu', 'linux'],
      },
      'isDefault': true,
      'connectionState': 'CONNECTED',
    });
    expect(capsule.isCapsule, isTrue);
    expect(capsule.isAce, isFalse);
    expect(capsule.capsuleId, 'cpl-abc123');
    expect(capsule.tags, ['gpu', 'linux']);
    expect(capsule.isDefault, isTrue);
    expect(capsule.displayLabel, 'cpl-abc123');

    final ace = CloudEnvironmentInfo.fromJson({
      'ace': <String, dynamic>{},
      'isDefault': false,
      'connectionState': 'READY',
    });
    expect(ace.isAce, isTrue);
    expect(ace.isCapsule, isFalse);
    expect(ace.capsuleId, isEmpty);
    expect(ace.displayLabel, 'ACE Cloud');
  });

  testWidgets(
    'empty ListEnvironments response enables on-demand ACE Cloud mode in UI and StartCascade',
    (tester) async {
      final backend = _CloudBackend()..environments = const [];
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);

      await _pumpFuture(tester, ctrl.initialize());
      await _pumpFuture(tester, ctrl.refreshCloudEnvironments());

      expect(ctrl.cloudEnvironments, isEmpty);
      expect(ctrl.cloudUnavailableReason, isNull);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: EnvironmentPickerButton(
                isCloud: ctrl.isCloudMode,
                cloudAvailable:
                    ctrl.cloudAvailable && ctrl.cloudUnavailableReason == null,
                cloudUnavailableReason: ctrl.cloudUnavailableReason,
                onSelected: ctrl.setExecutionMode,
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('This Computer'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Remote'));
      await tester.pumpAndSettle();
      expect(ctrl.isCloudMode, isTrue);

      const cloudProj = ProjectItem(
        id: 'cloud-proj-1',
        name: 'Cloud App',
        isCloud: true,
      );
      ctrl.setDraftProject(cloudProj);
      backend.rpcCalls.clear();

      final id = await _pumpFuture(tester, ctrl.createNewConversation());
      expect(id, isNotNull);

      final startCall = backend.rpcCalls.firstWhere(
        (c) => c.$1 == 'StartCascade',
      );
      expect(startCall.$2['backend'], 'BACKEND_TYPE_REMOTE_AICODE');
      expect(startCall.$2['cloudOptions'], {
        'environmentType': 'ENVIRONMENT_TYPE_ACE',
      });
      expect(startCall.$2['projectEnvConfig'], {'projectId': 'cloud-proj-1'});

      final warmupCall = backend.rpcCalls.firstWhere(
        (c) => c.$1 == 'WarmUpEnvironment',
      );
      expect(warmupCall.$2, {'cascadeId': id, 'projectId': 'cloud-proj-1'});
    },
  );

  testWidgets(
    'StartCascade chooses Capsule when default Capsule exists and ACE when default is ACE',
    (tester) async {
      final backend = _CloudBackend()
        ..environments = [
          {
            'ace': <String, dynamic>{},
            'isDefault': false,
          },
          {
            'capsule': {'capsuleId': 'cpl-default-1'},
            'isDefault': true,
          },
        ];
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);

      await _pumpFuture(tester, ctrl.initialize());
      await _pumpFuture(tester, ctrl.refreshCloudEnvironments());
      expect(ctrl.cloudEnvironments.length, 2);
      expect(ctrl.cloudUnavailableReason, isNull);

      ctrl.setExecutionMode('cloud');
      backend.rpcCalls.clear();
      await _pumpFuture(tester, ctrl.createNewConversation());
      final capsuleStart = backend.rpcCalls.firstWhere(
        (c) => c.$1 == 'StartCascade',
      );
      expect(capsuleStart.$2['cloudOptions'], {
        'environmentType': 'ENVIRONMENT_TYPE_CAPSULE',
        'capsuleId': 'cpl-default-1',
      });

      // Now flip default to ACE: must send ENVIRONMENT_TYPE_ACE, never empty capsuleId.
      backend.environments = [
        {
          'ace': <String, dynamic>{},
          'isDefault': true,
        },
        {
          'capsule': {'capsuleId': 'cpl-secondary'},
          'isDefault': false,
        },
      ];
      await _pumpFuture(tester, ctrl.refreshCloudEnvironments());
      backend.rpcCalls.clear();
      await _pumpFuture(tester, ctrl.createNewConversation());
      final aceStart = backend.rpcCalls.firstWhere(
        (c) => c.$1 == 'StartCascade',
      );
      expect(aceStart.$2['cloudOptions'], {
        'environmentType': 'ENVIRONMENT_TYPE_ACE',
      });
    },
  );

  testWidgets(
    'refreshCloudEnvironments maps error reasons and recovers automatically after auth succeeds',
    (tester) async {
      final backend = _CloudBackend()
        ..authValid = false
        ..listEnvironmentsError =
            'failed_precondition: cloud conversations are not enabled for this user (REMOTE_AGENT_NOT_AVAILABLE)';
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);

      await _pumpFuture(tester, ctrl.initialize());
      await _pumpFuture(tester, ctrl.refreshAuthAndProfile());
      await _pumpFuture(tester, ctrl.refreshCloudEnvironments());
      expect(
        ctrl.cloudUnavailableReason,
        'Cloud sandboxes are not enabled for this account.',
      );

      // Auth becomes valid and ListEnvironments succeeds -> cloudUnavailableReason clears.
      backend.authValid = true;
      backend.listEnvironmentsError = null;
      backend.environments = const [];
      await _pumpFuture(tester, ctrl.refreshAuthAndProfile());
      await tester.pump(const Duration(milliseconds: 100));
      expect(ctrl.cloudUnavailableReason, isNull);

      backend.listEnvironmentsError = 'unauthenticated: login required';
      await _pumpFuture(tester, ctrl.refreshCloudEnvironments());
      expect(
        ctrl.cloudUnavailableReason,
        'Sign in with an eligible account to use Cloud sandboxes.',
      );
    },
  );

  testWidgets(
    'switching execution mode clears incompatible draftProject while keeping typed draft text',
    (tester) async {
      final backend = _CloudBackend();
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);

      await _pumpFuture(tester, ctrl.initialize());
      const localProj = ProjectItem(
        id: 'local-proj-1',
        name: 'Local Repo',
        workspaceUris: ['file:///tmp/local-repo'],
        isCloud: false,
      );
      const cloudProj = ProjectItem(
        id: 'cloud-proj-1',
        name: 'Cloud Sandbox',
        isCloud: true,
      );

      ctrl.setDraftProject(localProj);
      ctrl.setDraftText(null, 'deploy fix');
      expect(ctrl.isCloudMode, isFalse);
      expect(ctrl.draftProject?.id, 'local-proj-1');

      ctrl.setExecutionMode('cloud');
      expect(ctrl.isCloudMode, isTrue);
      expect(ctrl.draftProject, isNull);
      expect(ctrl.getDraftText(null), 'deploy fix');

      ctrl.setDraftProject(cloudProj);
      expect(ctrl.isCloudMode, isTrue);
      expect(ctrl.draftProject?.id, 'cloud-proj-1');

      ctrl.setDraftProject(localProj);
      expect(ctrl.isCloudMode, isFalse);
      expect(ctrl.draftProject?.id, 'local-proj-1');
    },
  );
}
