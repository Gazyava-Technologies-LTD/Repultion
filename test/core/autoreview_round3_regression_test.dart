import 'dart:async';
import 'dart:convert';

import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

const _sshA = 'remote/rem-a/$kLanguageServerService';

class _R3Backend extends FakeNativeBackend {
  _R3Backend() : super(serverState: 'running', supportsEventWakeup: true);

  final List<(String service, String method, Map<String, dynamic> body)>
  rpcCalls = [];

  final Map<
    String,
    Future<({bool ok, Map<String, dynamic>? data, String? error})> Function(
      String service,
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
    rpcCalls.add((service, method, copy));
    final handler = handlers[method];
    if (handler != null) {
      handler(service, copy).then((res) {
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

class _R3Controller extends HermeticTestController {
  _R3Controller({required super.backend});

  @override
  Future<void> refreshRemotes() async {}

  @override
  Future<void> refreshWslDistros() async {}

  @override
  Future<void> checkBackendUpdates({bool silent = false}) async {}
}

void main() {
  group('Round 3 P1 #1: superseded cloud side-effect compensation & send barrier', () {
    test(
      'Turbo cloud succeeds -> becomes stale -> Request Review fails -> compensates cloud back to AUTO and blocks send if compensation fails',
      () async {
        final backend = _R3Backend();
        final turboCloudGate = Completer<void>();
        final cloudHistory = <String>[];
        var failRollback = false;

        backend.handlers['UpdatePermissionSettings'] = (_, body) async {
          final preset = body['preset'] as String;
          cloudHistory.add(preset);
          if (preset == 'AGENT_PERMISSION_PRESET_TURBO') {
            await turboCloudGate.future;
            return (ok: true, data: const <String, dynamic>{}, error: null);
          }
          if (preset == 'AGENT_PERMISSION_PRESET_REQUEST_REVIEW') {
            return (ok: false, data: null, error: 'review_rpc_failed');
          }
          if (preset == 'AGENT_PERMISSION_PRESET_AUTO' && failRollback) {
            return (ok: false, data: null, error: 'rollback_rpc_failed');
          }
          return (ok: true, data: const <String, dynamic>{}, error: null);
        };

        final ctrl = _R3Controller(backend: backend);
        addTearDown(ctrl.dispose);
        await ctrl.initialize();
        await ctrl.selectConversation('conv-1');

        // 1. Turbo cloud RPC starts (held), then Request Review supersedes it.
        final fTurbo = ctrl.setPermissionPreset(
          'AGENT_PERMISSION_PRESET_TURBO',
          saveAsGlobal: true,
        );
        await Future<void>.delayed(Duration.zero);
        final fReview = ctrl.setPermissionPreset(
          'AGENT_PERMISSION_PRESET_REQUEST_REVIEW',
          saveAsGlobal: true,
        );
        await Future<void>.delayed(Duration.zero);

        // Release Turbo (succeeds on cloud, then exits stale before Jetbox).
        // Request Review runs next and fails on cloud -> must compensate Turbo
        // back to confirmed AUTO!
        turboCloudGate.complete();
        await Future.wait([fTurbo, fReview]);

        expect(cloudHistory, [
          'AGENT_PERMISSION_PRESET_TURBO',
          'AGENT_PERMISSION_PRESET_REQUEST_REVIEW',
          'AGENT_PERMISSION_PRESET_AUTO',
        ]);
        expect(ctrl.globalPermissionPreset, 'AGENT_PERMISSION_PRESET_AUTO');

        // 2. Now repeat when compensating rollback ALSO fails -> sendMessage
        // must be blocked until reconciliation succeeds.
        cloudHistory.clear();
        failRollback = true;
        final gate2 = Completer<void>();
        backend.handlers['UpdatePermissionSettings'] = (_, body) async {
          final preset = body['preset'] as String;
          cloudHistory.add(preset);
          if (preset == 'AGENT_PERMISSION_PRESET_TURBO') {
            await gate2.future;
            return (ok: true, data: const <String, dynamic>{}, error: null);
          }
          if (preset == 'AGENT_PERMISSION_PRESET_REQUEST_REVIEW') {
            return (ok: false, data: null, error: 'review_rpc_failed');
          }
          return (ok: false, data: null, error: 'rollback_rpc_failed');
        };

        final fTurbo2 = ctrl.setPermissionPreset(
          'AGENT_PERMISSION_PRESET_TURBO',
          saveAsGlobal: true,
        );
        await Future<void>.delayed(Duration.zero);
        final fReview2 = ctrl.setPermissionPreset(
          'AGENT_PERMISSION_PRESET_REQUEST_REVIEW',
          saveAsGlobal: true,
        );
        await Future<void>.delayed(Duration.zero);
        gate2.complete();
        await Future.wait([fTurbo2, fReview2]);

        backend.rpcCalls.clear();
        await ctrl.sendMessage('must be blocked while cloud is unreconciled');
        expect(
          backend.rpcCalls.where((c) => c.$2 == 'SendUserCascadeMessage'),
          isEmpty,
        );
      },
    );
  });

  group('Round 3 P1 #2: send barrier re-checks newer presets selected mid-flight', () {
    test(
      'send started during global Turbo A waits for Request Review B selected while awaiting A',
      () async {
        final backend = _R3Backend();
        final gateA = Completer<void>();
        final gateB = Completer<void>();
        final events = <String>[];

        backend.handlers['UpdatePermissionSettings'] = (_, body) async {
          final preset = body['preset'] as String;
          if (preset == 'AGENT_PERMISSION_PRESET_TURBO') {
            await gateA.future;
            events.add('cloud:TURBO');
          } else if (preset == 'AGENT_PERMISSION_PRESET_REQUEST_REVIEW') {
            await gateB.future;
            events.add('cloud:REVIEW');
          }
          return (ok: true, data: const <String, dynamic>{}, error: null);
        };
        backend.handlers['JetboxWriteState'] = (_, body) async {
          final preset =
              ((body['userConfig'] as Map)['userSettings']
                      as Map)['permissionPreset']
                  as String;
          events.add('jetbox:$preset');
          return (ok: true, data: const <String, dynamic>{}, error: null);
        };
        backend.handlers['SendUserCascadeMessage'] = (_, _) async {
          events.add('send');
          return (ok: true, data: const <String, dynamic>{}, error: null);
        };

        final ctrl = _R3Controller(backend: backend);
        addTearDown(ctrl.dispose);
        await ctrl.initialize();
        await ctrl.selectConversation('conv-1');

        // Start Turbo A (gated).
        final fA = ctrl.setPermissionPreset(
          'AGENT_PERMISSION_PRESET_TURBO',
          saveAsGlobal: true,
        );
        await Future<void>.delayed(Duration.zero);

        // Start send while Turbo A is in flight.
        final sendFuture = ctrl.sendMessage('hello');
        await Future<void>.delayed(Duration.zero);

        // While send is awaiting Turbo A, user switches to Request Review B (gated).
        final fB = ctrl.setPermissionPreset(
          'AGENT_PERMISSION_PRESET_REQUEST_REVIEW',
          saveAsGlobal: true,
        );
        await Future<void>.delayed(Duration.zero);

        // Complete Turbo A -> send must STILL NOT fire because Review B is pending!
        gateA.complete();
        await fA;
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(events, isNot(contains('send')));

        // Complete Review B -> Jetbox Review finishes -> THEN send fires!
        gateB.complete();
        await Future.wait([fB, sendFuture]);

        final jetboxReviewIdx = events.indexOf(
          'jetbox:AGENT_PERMISSION_PRESET_REQUEST_REVIEW',
        );
        final sendIdx = events.indexOf('send');
        expect(jetboxReviewIdx, greaterThanOrEqualTo(0));
        expect(sendIdx, greaterThan(jetboxReviewIdx));
      },
    );

    test(
      'send started during per-CID Turbo A waits for per-CID Request Review B selected mid-flight',
      () async {
        final backend = _R3Backend();
        final gateA = Completer<void>();
        final gateB = Completer<void>();
        final events = <String>[];

        backend.handlers['UpdateConversationAnnotations'] = (_, body) async {
          final preset =
              (body['annotations'] as Map)['permissionPreset'] as String;
          if (preset == 'AGENT_PERMISSION_PRESET_TURBO') {
            await gateA.future;
            events.add('ann:TURBO');
          } else if (preset == 'AGENT_PERMISSION_PRESET_REQUEST_REVIEW') {
            await gateB.future;
            events.add('ann:REVIEW');
          }
          return (ok: true, data: const <String, dynamic>{}, error: null);
        };
        backend.handlers['SendUserCascadeMessage'] = (_, _) async {
          events.add('send');
          return (ok: true, data: const <String, dynamic>{}, error: null);
        };

        final ctrl = _R3Controller(backend: backend);
        addTearDown(ctrl.dispose);
        await ctrl.initialize();
        await ctrl.selectConversation('conv-cid');

        final fA = ctrl.setPermissionPreset(
          'AGENT_PERMISSION_PRESET_TURBO',
          saveAsGlobal: false,
        );
        await Future<void>.delayed(Duration.zero);

        final sendFuture = ctrl.sendMessage('run tool');
        await Future<void>.delayed(Duration.zero);

        final fB = ctrl.setPermissionPreset(
          'AGENT_PERMISSION_PRESET_REQUEST_REVIEW',
          saveAsGlobal: false,
        );
        await Future<void>.delayed(Duration.zero);

        gateA.complete();
        await fA;
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(events, isNot(contains('send')));

        gateB.complete();
        await Future.wait([fB, sendFuture]);

        expect(events, ['ann:TURBO', 'ann:REVIEW', 'send']);
      },
    );
  });

  group('Round 3 P1 #3: rejected conversation annotation on global save blocks send', () {
    test(
      'global Request Review after local Turbo fails closed when UpdateConversationAnnotations rejects',
      () async {
        final backend = _R3Backend();
        var rejectReviewAnnotation = false;
        backend.handlers['UpdateConversationAnnotations'] = (_, body) async {
          final preset =
              (body['annotations'] as Map)['permissionPreset'] as String;
          if (rejectReviewAnnotation &&
              preset == 'AGENT_PERMISSION_PRESET_REQUEST_REVIEW') {
            return (ok: false, data: null, error: 'annotation_write_denied');
          }
          return (ok: true, data: const <String, dynamic>{}, error: null);
        };

        final ctrl = _R3Controller(backend: backend);
        addTearDown(ctrl.dispose);
        await ctrl.initialize();
        await ctrl.selectConversation('conv-override');

        // Set local Turbo on conv-override (succeeds on server).
        await ctrl.setPermissionPreset(
          'AGENT_PERMISSION_PRESET_TURBO',
          saveAsGlobal: false,
        );

        // Now save global Request Review while annotation update is rejected.
        rejectReviewAnnotation = true;
        await ctrl.setPermissionPreset(
          'AGENT_PERMISSION_PRESET_REQUEST_REVIEW',
          saveAsGlobal: true,
        );
        expect(ctrl.lastError, contains('annotation_write_denied'));

        // Send on conv-override must be BLOCKED until annotation is updated,
        // and the unsent text is safely restored into the composer draft.
        backend.rpcCalls.clear();
        await ctrl.sendMessage('must not run under stale Turbo annotation');
        expect(
          backend.rpcCalls.where((c) => c.$2 == 'SendUserCascadeMessage'),
          isEmpty,
        );
        expect(
          ctrl.getDraftText('conv-override'),
          'must not run under stale Turbo annotation',
        );

        // Once annotation update succeeds, retrying confirms and sends.
        rejectReviewAnnotation = false;
        backend.rpcCalls.clear();
        await ctrl.sendMessage('retry after annotation recovers');
        expect(
          backend.rpcCalls.where(
            (c) => c.$2 == 'UpdateConversationAnnotations',
          ),
          hasLength(1),
        );
        expect(
          backend.rpcCalls.where((c) => c.$2 == 'SendUserCascadeMessage'),
          hasLength(1),
        );
      },
    );
  });

  group('Round 3 P2: SSH dirty draft survives A -> B -> A host switch with conflict check', () {
    test(
      'dirty SSH draft on host A restores after A -> B -> A and detects remote conflict if changed',
      () async {
        final backend = _R3Backend();
        var hostAContent = 'host-a: v1';
        const hostBContent = 'host-b: different';

        backend.handlers['ReadFile'] = (service, _) async {
          final text = service == _sshA ? hostAContent : hostBContent;
          return (
            ok: true,
            data: {'content': base64.encode(utf8.encode(text))},
            error: null,
          );
        };

        final ctrl = _R3Controller(backend: backend);
        addTearDown(ctrl.dispose);
        await ctrl.initialize();

        const uri = 'file:///srv/app.yaml';

        // 1. Open and edit on SSH host A.
        await ctrl.selectRemoteHost('rem-a');
        await ctrl.openFile(uri);
        expect(ctrl.openedFileContent, 'host-a: v1');
        ctrl.updateOpenedFileContent('host-a: unsaved draft');
        expect(ctrl.openedFileDirty, isTrue);

        // 2. Switch to SSH host B: preview closes, opening same URI on B reads B.
        await ctrl.selectRemoteHost('rem-b');
        expect(ctrl.openedFileUri, isNull);
        await ctrl.openFile(uri);
        expect(ctrl.openedFileContent, 'host-b: different');
        expect(ctrl.openedFileDirty, isFalse);

        // 3. Switch back to SSH host A (new serverContext) -> draft is restored
        // cleanly when remote content still matches base!
        await ctrl.selectRemoteHost('rem-a');
        await ctrl.openFile(uri);
        expect(ctrl.openedFileContent, 'host-a: unsaved draft');
        expect(ctrl.openedFileDirty, isTrue);
        expect(ctrl.openedFileConflict, isNull);

        // 4. Now remote file on host A changes externally while away (A -> B -> A):
        // draft still restores AND conflict is flagged against new server bytes.
        await ctrl.selectRemoteHost('rem-b');
        hostAContent = 'host-a: v2 from server';
        await ctrl.selectRemoteHost('rem-a');
        await ctrl.openFile(uri);
        expect(ctrl.openedFileContent, 'host-a: unsaved draft');
        expect(ctrl.openedFileDirty, isTrue);
        expect(ctrl.openedFileConflict, isNotNull);
        expect(
          utf8.decode(ctrl.openedFileConflict!.disk!),
          'host-a: v2 from server',
        );
      },
    );
  });

  group('Round 4 P1 #1-#2: stale Jetbox compensation and superseded annotation retry', () {
    test(
      'P1 #1: Turbo succeeds cloud + gated Jetbox -> becomes stale -> Request Review fails -> compensates both cloud and Jetbox (or blocks send if Jetbox rollback fails)',
      () async {
        final backend = _R3Backend();
        final jetboxGate = Completer<void>();
        final cloudHistory = <String>[];
        final jetboxHistory = <String>[];
        var failJetboxRollback = false;

        backend.handlers['UpdatePermissionSettings'] = (_, body) async {
          final preset = body['preset'] as String;
          cloudHistory.add(preset);
          if (preset == 'AGENT_PERMISSION_PRESET_REQUEST_REVIEW') {
            return (ok: false, data: null, error: 'review_cloud_failed');
          }
          return (ok: true, data: const <String, dynamic>{}, error: null);
        };
        backend.handlers['JetboxWriteState'] = (_, body) async {
          final preset =
              ((body['userConfig'] as Map)['userSettings']
                      as Map)['permissionPreset']
                  as String;
          jetboxHistory.add(preset);
          if (preset == 'AGENT_PERMISSION_PRESET_TURBO' &&
              !jetboxGate.isCompleted) {
            await jetboxGate.future;
          }
          if (failJetboxRollback && preset == 'AGENT_PERMISSION_PRESET_AUTO') {
            return (ok: false, data: null, error: 'jetbox_rollback_failed');
          }
          return (ok: true, data: const <String, dynamic>{}, error: null);
        };

        final ctrl = _R3Controller(backend: backend);
        addTearDown(ctrl.dispose);
        await ctrl.initialize();
        await ctrl.selectConversation('conv-jb');

        // 1. Turbo writes cloud OK, pauses at Jetbox. User picks Request Review.
        final fTurbo = ctrl.setPermissionPreset(
          'AGENT_PERMISSION_PRESET_TURBO',
          saveAsGlobal: true,
        );
        await pumpUntil(
          () => jetboxHistory.contains('AGENT_PERMISSION_PRESET_TURBO'),
        );
        final fReview = ctrl.setPermissionPreset(
          'AGENT_PERMISSION_PRESET_REQUEST_REVIEW',
          saveAsGlobal: true,
        );
        await Future<void>.delayed(Duration.zero);

        // Jetbox Turbo succeeds -> exits stale; Request Review fails on cloud ->
        // BOTH cloud AND Jetbox must be compensated back to AUTO!
        jetboxGate.complete();
        await Future.wait([fTurbo, fReview]);

        expect(cloudHistory, [
          'AGENT_PERMISSION_PRESET_TURBO',
          'AGENT_PERMISSION_PRESET_REQUEST_REVIEW',
          'AGENT_PERMISSION_PRESET_AUTO',
        ]);
        expect(jetboxHistory, [
          'AGENT_PERMISSION_PRESET_TURBO',
          'AGENT_PERMISSION_PRESET_AUTO',
        ]);
        expect(ctrl.globalPermissionPreset, 'AGENT_PERMISSION_PRESET_AUTO');

        // 2. Repeat when Jetbox rollback FAILS -> sendMessage MUST be blocked!
        cloudHistory.clear();
        jetboxHistory.clear();
        failJetboxRollback = true;
        final gate2 = Completer<void>();
        backend.handlers['JetboxWriteState'] = (_, body) async {
          final preset =
              ((body['userConfig'] as Map)['userSettings']
                      as Map)['permissionPreset']
                  as String;
          jetboxHistory.add(preset);
          if (preset == 'AGENT_PERMISSION_PRESET_TURBO' && !gate2.isCompleted) {
            await gate2.future;
          }
          if (preset == 'AGENT_PERMISSION_PRESET_AUTO') {
            return (ok: false, data: null, error: 'jetbox_rollback_failed');
          }
          return (ok: true, data: const <String, dynamic>{}, error: null);
        };

        final fTurbo2 = ctrl.setPermissionPreset(
          'AGENT_PERMISSION_PRESET_TURBO',
          saveAsGlobal: true,
        );
        await pumpUntil(
          () => jetboxHistory.contains('AGENT_PERMISSION_PRESET_TURBO'),
        );
        final fReview2 = ctrl.setPermissionPreset(
          'AGENT_PERMISSION_PRESET_REQUEST_REVIEW',
          saveAsGlobal: true,
        );
        await Future<void>.delayed(Duration.zero);
        gate2.complete();
        await Future.wait([fTurbo2, fReview2]);

        backend.rpcCalls.clear();
        await ctrl.sendMessage('blocked while Jetbox stays stale Turbo');
        expect(
          backend.rpcCalls.where((c) => c.$2 == 'SendUserCascadeMessage'),
          isEmpty,
        );
      },
    );

    test(
      'P1 #2: rejected global Turbo annotation -> successful local Request Review -> send keeps Request Review without retrying stale Turbo',
      () async {
        final backend = _R3Backend();
        final appliedAnnotations = <String>[];
        var rejectTurboAnnotation = false;

        backend.handlers['UpdateConversationAnnotations'] = (_, body) async {
          final preset =
              (body['annotations'] as Map)['permissionPreset'] as String;
          if (rejectTurboAnnotation &&
              preset == 'AGENT_PERMISSION_PRESET_TURBO') {
            return (ok: false, data: null, error: 'turbo_ann_rejected');
          }
          appliedAnnotations.add(preset);
          return (ok: true, data: const <String, dynamic>{}, error: null);
        };

        final ctrl = _R3Controller(backend: backend);
        addTearDown(ctrl.dispose);
        await ctrl.initialize();
        await ctrl.selectConversation('conv-r4');

        // Start with a local AUTO override so global Turbo triggers annotation rewrite.
        await ctrl.setPermissionPreset(
          'AGENT_PERMISSION_PRESET_AUTO',
          saveAsGlobal: false,
        );

        // Global Turbo saves cloud+Jetbox OK, but annotation rewrite for conv-r4 fails.
        rejectTurboAnnotation = true;
        await ctrl.setPermissionPreset(
          'AGENT_PERMISSION_PRESET_TURBO',
          saveAsGlobal: true,
        );
        expect(ctrl.lastError, contains('turbo_ann_rejected'));

        // User then explicitly picks local Request Review -> succeeds!
        rejectTurboAnnotation = false;
        appliedAnnotations.clear();
        await ctrl.setPermissionPreset(
          'AGENT_PERMISSION_PRESET_REQUEST_REVIEW',
          saveAsGlobal: false,
        );
        expect(appliedAnnotations, ['AGENT_PERMISSION_PRESET_REQUEST_REVIEW']);
        expect(
          ctrl.effectivePermissionPreset,
          'AGENT_PERMISSION_PRESET_REQUEST_REVIEW',
        );

        // Next send must NOT replay stale Turbo annotation and must preserve Review!
        backend.rpcCalls.clear();
        await ctrl.sendMessage('run under review');
        expect(
          backend.rpcCalls.where(
            (c) => c.$2 == 'UpdateConversationAnnotations',
          ),
          isEmpty,
        );
        expect(
          backend.rpcCalls.where((c) => c.$2 == 'SendUserCascadeMessage'),
          hasLength(1),
        );
        expect(appliedAnnotations.last, 'AGENT_PERMISSION_PRESET_REQUEST_REVIEW');
        expect(
          ctrl.effectivePermissionPreset,
          'AGENT_PERMISSION_PRESET_REQUEST_REVIEW',
        );
      },
    );
  });
}
