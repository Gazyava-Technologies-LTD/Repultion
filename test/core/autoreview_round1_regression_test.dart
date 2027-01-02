import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/models.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _ControlledRpcBackend extends FakeNativeBackend {
  _ControlledRpcBackend()
    : super(serverState: 'running', supportsEventWakeup: true);

  final List<(String method, Map<String, dynamic> body)> rpcCalls = [];
  final Map<
    String,
    Future<({bool ok, Map<String, dynamic>? data, String? error})> Function(
      Map<String, dynamic> body,
    )
  >
  handlers = {};

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    final copy = Map<String, dynamic>.from(body);
    rpcCalls.add((method, copy));
    final handler = handlers[method];
    if (handler != null) {
      handler(copy).then((res) {
        enqueueEvent(
          CoreEvent(
            type: 'rpcResult',
            raw: {
              'requestId': requestId,
              'ok': res.ok,
              if (res.ok) 'data': res.data ?? const <String, dynamic>{},
              if (!res.ok) 'error': res.error ?? 'rpc error',
            },
          ),
        );
      });
      return;
    }
    scheduleMicrotask(() {
      enqueueEvent(
        CoreEvent(
          type: 'rpcResult',
          raw: {
            'requestId': requestId,
            'ok': true,
            'data': const <String, dynamic>{},
          },
        ),
      );
    });
  }
}

class _TestController extends HermeticTestController {
  _TestController({required super.backend});

  Future<void>? ensurePermissionSyncedForTest(String cascadeId) =>
      serverPreferences.ensureConversationPermissionSynced(cascadeId);
}

Future<void> _restartServerContext(_ControlledRpcBackend backend) async {
  backend.enqueueEvent(
    const CoreEvent(
      type: 'serverStatus',
      raw: {
        'status': {'state': 'stopped', 'port': 0},
      },
    ),
  );
  await Future<void>.delayed(const Duration(milliseconds: 10));
  backend.enqueueEvent(
    const CoreEvent(
      type: 'serverStatus',
      raw: {
        'status': {'state': 'running', 'port': 41002},
      },
    ),
  );
  await Future<void>.delayed(const Duration(milliseconds: 10));
}

void main() {
  group('P1 #1-#4: permission sync scoping, serialization, fail-closed, queue safety', () {
    test(
      'P1 #1: conversation-local Turbo on B does not leak to A and does not fall back to Jetbox',
      () async {
        final backend = _ControlledRpcBackend();
        backend.handlers['UpdateConversationAnnotations'] = (_) async =>
            (ok: false, data: null, error: 'permission_denied');
        final ctrl = _TestController(backend: backend);
        addTearDown(ctrl.dispose);

        await ctrl.initialize();
        await ctrl.selectConversation('conv-A');
        await ctrl.selectConversation('conv-B');

        await ctrl.setPermissionPreset(
          'AGENT_PERMISSION_PRESET_TURBO',
          saveAsGlobal: false,
        );

        // Failed conversation override must NOT fall back to global JetboxWriteState.
        expect(
          backend.rpcCalls.where((c) => c.$1 == 'JetboxWriteState'),
          isEmpty,
        );
        // Conversation-local preset rolled back on failure.
        expect(ctrl.effectivePermissionPreset, 'AGENT_PERMISSION_PRESET_AUTO');

        // Now allow UpdateConversationAnnotations for conv-B only.
        backend.handlers['UpdateConversationAnnotations'] = (_) async =>
            (ok: true, data: const <String, dynamic>{}, error: null);
        await ctrl.setPermissionPreset(
          'AGENT_PERMISSION_PRESET_TURBO',
          saveAsGlobal: false,
        );
        expect(ctrl.effectivePermissionPreset, 'AGENT_PERMISSION_PRESET_TURBO');

        // Ensuring sync for conv-A must NOT send conv-B's Turbo override.
        backend.rpcCalls.clear();
        final syncA = ctrl.ensurePermissionSyncedForTest('conv-A');
        if (syncA != null) await syncA;
        expect(
          backend.rpcCalls.where(
            (c) =>
                c.$1 == 'UpdateConversationAnnotations' ||
                c.$1 == 'JetboxWriteState',
          ),
          isEmpty,
        );
      },
    );

    test(
      'P1 #3: rapid global preset switches serialize and prevent delayed Turbo overwriting Request Review',
      () async {
        final backend = _ControlledRpcBackend();
        final firstUpdateGate = Completer<void>();
        var updateCalls = 0;
        final jetboxPresets = <String>[];

        backend.handlers['UpdatePermissionSettings'] = (body) async {
          updateCalls++;
          if (updateCalls == 1) {
            await firstUpdateGate.future;
          }
          return (ok: true, data: const <String, dynamic>{}, error: null);
        };
        backend.handlers['JetboxWriteState'] = (body) async {
          final preset =
              ((body['userConfig'] as Map)['userSettings']
                      as Map)['permissionPreset']
                  as String;
          jetboxPresets.add(preset);
          return (ok: true, data: const <String, dynamic>{}, error: null);
        };

        final ctrl = _TestController(backend: backend);
        addTearDown(ctrl.dispose);
        await ctrl.initialize();

        // User clicks Turbo, then immediately switches to Request Review.
        final turboFuture = ctrl.setPermissionPreset(
          'AGENT_PERMISSION_PRESET_TURBO',
          saveAsGlobal: true,
        );
        final reviewFuture = ctrl.setPermissionPreset(
          'AGENT_PERMISSION_PRESET_REQUEST_REVIEW',
          saveAsGlobal: true,
        );

        // Release the delayed Turbo UpdatePermissionSettings response.
        firstUpdateGate.complete();
        await Future.wait([turboFuture, reviewFuture]);

        // Delayed Turbo must have been dropped BEFORE JetboxWriteState;
        // only Request Review may be written to Jetbox.
        expect(jetboxPresets, ['AGENT_PERMISSION_PRESET_REQUEST_REVIEW']);
        expect(
          ctrl.globalPermissionPreset,
          'AGENT_PERMISSION_PRESET_REQUEST_REVIEW',
        );
      },
    );

    test(
      'P1 #4: cloud UpdatePermissionSettings success does not mask JetboxWriteState failure (fail closed)',
      () async {
        final backend = _ControlledRpcBackend();
        backend.handlers['UpdatePermissionSettings'] = (_) async =>
            (ok: true, data: const <String, dynamic>{}, error: null);
        backend.handlers['JetboxWriteState'] = (_) async =>
            (ok: false, data: null, error: 'disk_write_failed');

        final ctrl = _TestController(backend: backend);
        addTearDown(ctrl.dispose);
        await ctrl.initialize();

        await ctrl.setPermissionPreset(
          'AGENT_PERMISSION_PRESET_TURBO',
          saveAsGlobal: true,
        );

        // Must fail closed and roll back UI preset.
        expect(ctrl.globalPermissionPreset, 'AGENT_PERMISSION_PRESET_AUTO');
        expect(ctrl.lastError, contains('disk_write_failed'));
      },
    );

    test(
      'P1 #2: session/profile change during permission sync preserves queued message instead of dropping it',
      () async {
        final backend = _ControlledRpcBackend();
        final permGate = Completer<void>();
        backend.handlers['UpdateConversationAnnotations'] = (_) async {
          await permGate.future;
          return (ok: true, data: const <String, dynamic>{}, error: null);
        };

        final ctrl = _TestController(backend: backend);
        addTearDown(ctrl.dispose);
        await ctrl.initialize();
        await ctrl.selectConversation('conv-q');

        // Start a conversation-local override whose RPC stays pending.
        unawaited(
          ctrl.setPermissionPreset(
            'AGENT_PERMISSION_PRESET_TURBO',
            saveAsGlobal: false,
          ),
        );
        await Future<void>.delayed(Duration.zero);

        // Mark conv-q running so sendMessage queues it, then force immediate send.
        backend.enqueueEvent(
          CoreEvent(
            type: 'streamMessage',
            raw: {
              'streamId': 'agent_state',
              'payload': {
                'update': {
                  'conversationId': 'conv-q',
                  'status': 'CASCADE_RUN_STATUS_RUNNING',
                },
              },
            },
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 10));
        await ctrl.sendMessage('queued payload');
        expect(ctrl.queuedMessages, hasLength(1));
        final qMsg = ctrl.queuedMessages.single;

        final sendFuture = ctrl.sendQueuedMessageNow(qMsg);
        await Future<void>.delayed(Duration.zero);

        // Simulate serverContext bump (profile/host change) while permSync is awaiting.
        await _restartServerContext(backend);
        permGate.complete();
        await sendFuture;

        // Message must NOT have been removed as "sent" and SendUserCascadeMessage
        // must not have been called.
        expect(
          backend.rpcCalls.where((c) => c.$1 == 'SendUserCascadeMessage'),
          isEmpty,
        );
        expect(ctrl.queuedMessages, hasLength(1));
        expect(ctrl.queuedMessages.single.error, isNotNull);
      },
    );
  });

  group('P1 #5-#6 & P2 #9: workspace isolation, ReadFile integrity, trust scoping', () {
    test(
      'P1 #5: local dirty edit does not suppress Cloud ReadFile and Cloud file stays read-only after switching back to local',
      () async {
        final tmpDir = await Directory.systemTemp.createTemp('agy_iso_');
        addTearDown(() => deleteTempDirWithRetry(tmpDir));
        final localFile = File(
          '${tmpDir.path}${Platform.pathSeparator}main.dart',
        );
        await localFile.writeAsString('local disk content');
        final uri = Uri.file(localFile.path).toString();

        final backend = _ControlledRpcBackend();
        backend.handlers['GetAllCascadeTrajectories'] = (_) async => (
          ok: true,
          data: {
            'trajectorySummaries': {
              'cloud-1': {
                'summary': 'Cloud chat',
                'isCloud': true,
                'trajectoryId': 't-cloud-1',
              },
              'local-1': {
                'summary': 'Local chat',
                'isCloud': false,
                'trajectoryId': 't-local-1',
              },
            },
          },
          error: null,
        );
        backend.handlers['ReadFile'] = (_) async => (
          ok: true,
          data: {'content': base64.encode(utf8.encode('cloud remote content'))},
          error: null,
        );

        final ctrl = _TestController(backend: backend);
        addTearDown(ctrl.dispose);
        await ctrl.initialize();
        await ctrl.refreshConversations();

        // Open and dirty the local file.
        await ctrl.selectConversation('local-1');
        await ctrl.openFile(uri);
        ctrl.updateOpenedFileContent('dirty local unsaved draft');
        expect(ctrl.openedFileDirty, isTrue);

        // Switch to Cloud conversation and open the same URI.
        await ctrl.selectConversation('cloud-1');
        await ctrl.openFile(uri);
        // Must read from Cloud server, NOT show local dirty draft!
        expect(ctrl.openedFileContent, 'cloud remote content');
        expect(ctrl.openedFileReadOnly, isTrue);

        // Switch back to local conversation while Cloud file is still displayed:
        // it must REMAIN read-only until a local file is explicitly opened!
        await ctrl.selectConversation('local-1');
        expect(ctrl.openedFileReadOnly, isTrue);
      },
    );

    test(
      'P1 #6: ReadFile fails instead of returning truncated prefix when continuation chunk has no content or no progress',
      () async {
        final backend = _ControlledRpcBackend();
        var calls = 0;
        backend.handlers['ReadFile'] = (body) async {
          calls++;
          if (calls == 1) {
            return (
              ok: true,
              data: {
                'content': base64.encode(utf8.encode('PART1')),
                'truncated': true,
              },
              error: null,
            );
          }
          // Missing content on continuation chunk.
          return (ok: true, data: const <String, dynamic>{}, error: null);
        };

        final ctrl = _TestController(backend: backend);
        addTearDown(ctrl.dispose);
        await ctrl.initialize();

        final tmpDir = await Directory.systemTemp.createTemp('agy_dl_');
        addTearDown(() => deleteTempDirWithRetry(tmpDir));
        final dest = '${tmpDir.path}${Platform.pathSeparator}out.bin';

        final res = await ctrl.downloadRemoteFile(
          'file:///remote/out.bin',
          dest,
        );
        expect(res.ok, isFalse);
        expect(File(dest).existsSync(), isFalse);

        // Also verify empty chunk with truncated=true fails.
        calls = 0;
        backend.handlers['ReadFile'] = (body) async {
          calls++;
          if (calls == 1) {
            return (
              ok: true,
              data: {
                'content': base64.encode(utf8.encode('PART1')),
                'truncated': true,
              },
              error: null,
            );
          }
          return (
            ok: true,
            data: {'content': '', 'truncated': true},
            error: null,
          );
        };
        final res2 = await ctrl.downloadRemoteFile(
          'file:///remote/out.bin',
          dest,
        );
        expect(res2.ok, isFalse);
        expect(File(dest).existsSync(), isFalse);
      },
    );

    test(
      'P2 #9: workspaceTrustFor is scoped by serverContext and rejects stale SetWorkspaceTrust replies',
      () async {
        final backend = _ControlledRpcBackend();
        final gate = Completer<void>();
        backend.handlers['SetWorkspaceTrust'] = (_) async {
          await gate.future;
          return (ok: true, data: {'trusted': true}, error: null);
        };

        final ctrl = _TestController(backend: backend);
        addTearDown(ctrl.dispose);
        await ctrl.initialize();

        expect(ctrl.workspaceTrustFor('/repo/app'), isNull);

        final req = ctrl.setWorkspaceTrust(paths: ['/repo/app'], trusted: true);
        await Future<void>.delayed(Duration.zero);

        // Context changes before RPC finishes -> stale reply must be discarded.
        await _restartServerContext(backend);
        gate.complete();
        final result = await req;
        expect(result, isNull);
        expect(ctrl.workspaceTrustFor('/repo/app'), isNull);

        // Now complete normally in current context, then switch context -> isolated.
        backend.handlers['SetWorkspaceTrust'] = (_) async =>
            (ok: true, data: {'trusted': true}, error: null);
        final okStatus = await ctrl.setWorkspaceTrust(
          paths: ['/repo/app'],
          trusted: true,
        );
        expect(okStatus?.trusted, isTrue);
        expect(ctrl.workspaceTrustFor('/repo/app')?.trusted, isTrue);

        await _restartServerContext(backend);
        expect(ctrl.workspaceTrustFor('/repo/app'), isNull);
      },
    );
  });
}
