import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/design/motion_controls.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

const _sshRemoteService = 'remote/rem-1/$kLanguageServerService';

class _R2Backend extends FakeNativeBackend {
  _R2Backend() : super(serverState: 'running', supportsEventWakeup: true);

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

class _R2Controller extends HermeticTestController {
  _R2Controller({required super.backend});

  @override
  Future<void> refreshRemotes() async {}

  @override
  Future<void> refreshWslDistros() async {}

  @override
  Future<void> checkBackendUpdates({bool silent = false}) async {}

  Future<String?> startConversationForTest() =>
      chatController.createNewConversation();

  String? localPermissionPresetForTest(String cascadeId) =>
      serverPreferences.localPermissionPresetFor(cascadeId);

  Future<void>? ensurePermissionSyncedForTest(String cascadeId) =>
      serverPreferences.ensureConversationPermissionSynced(cascadeId);
}

void main() {
  group('Round 2 P1 #1: draft permission preset captured before StartCascade', () {
    test(
      'gated StartCascade for draft A -> switch to B Turbo -> response A does not give A Turbo',
      () async {
        final backend = _R2Backend();
        final startGate = Completer<void>();
        backend.handlers['StartCascade'] = (_, _) async {
          await startGate.future;
          return (ok: true, data: {'cascadeId': 'conv-A'}, error: null);
        };

        final ctrl = _R2Controller(backend: backend);
        addTearDown(ctrl.dispose);
        await ctrl.initialize();

        // Draft A has no local override (uses global AUTO).
        ctrl.startNewDraft();
        final startFuture = ctrl.startConversationForTest();
        await Future<void>.delayed(Duration.zero);

        // Before StartCascade resolves, user switches to B and sets Turbo.
        await ctrl.selectConversation('conv-B');
        await ctrl.setPermissionPreset(
          'AGENT_PERMISSION_PRESET_TURBO',
          saveAsGlobal: false,
        );
        expect(
          ctrl.localPermissionPresetForTest('conv-B'),
          'AGENT_PERMISSION_PRESET_TURBO',
        );

        // Now resolve StartCascade for draft A.
        startGate.complete();
        final createdId = await startFuture;
        expect(createdId, 'conv-A');

        // A must NOT inherit B's live Turbo override.
        expect(ctrl.localPermissionPresetForTest('conv-A'), isNull);
      },
    );
  });

  group('Round 2 P1 #2: serialized cloud + annotation writes', () {
    test(
      'rapid global Turbo -> Request Review serializes both UpdatePermissionSettings and JetboxWriteState',
      () async {
        final backend = _R2Backend();
        final firstCloudGate = Completer<void>();
        final cloudOrder = <String>[];
        final jetboxOrder = <String>[];
        var cloudCalls = 0;

        backend.handlers['UpdatePermissionSettings'] = (_, body) async {
          cloudCalls++;
          final preset = body['preset'] as String;
          if (cloudCalls == 1) {
            await firstCloudGate.future;
          }
          cloudOrder.add(preset);
          return (ok: true, data: const <String, dynamic>{}, error: null);
        };
        backend.handlers['JetboxWriteState'] = (_, body) async {
          final preset =
              ((body['userConfig'] as Map)['userSettings']
                      as Map)['permissionPreset']
                  as String;
          jetboxOrder.add(preset);
          return (ok: true, data: const <String, dynamic>{}, error: null);
        };

        final ctrl = _R2Controller(backend: backend);
        addTearDown(ctrl.dispose);
        await ctrl.initialize();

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

        // Second cloud write must wait for the first one so Turbo can never
        // overtake Request Review on the server.
        expect(cloudCalls, 1);

        firstCloudGate.complete();
        await Future.wait([fTurbo, fReview]);

        expect(cloudOrder, [
          'AGENT_PERMISSION_PRESET_TURBO',
          'AGENT_PERMISSION_PRESET_REQUEST_REVIEW',
        ]);
        expect(jetboxOrder, ['AGENT_PERMISSION_PRESET_REQUEST_REVIEW']);
        expect(
          ctrl.globalPermissionPreset,
          'AGENT_PERMISSION_PRESET_REQUEST_REVIEW',
        );
      },
    );

    test(
      'rapid per-conversation Turbo -> Request Review serializes UpdateConversationAnnotations and barrier waits for final state',
      () async {
        final backend = _R2Backend();
        final firstAnnGate = Completer<void>();
        final annOrder = <String>[];
        var annCalls = 0;

        backend.handlers['UpdateConversationAnnotations'] = (_, body) async {
          annCalls++;
          final preset =
              (body['annotations'] as Map)['permissionPreset'] as String;
          if (annCalls == 1) {
            await firstAnnGate.future;
          }
          annOrder.add(preset);
          return (ok: true, data: const <String, dynamic>{}, error: null);
        };

        final ctrl = _R2Controller(backend: backend);
        addTearDown(ctrl.dispose);
        await ctrl.initialize();
        await ctrl.selectConversation('conv-1');

        final fTurbo = ctrl.setPermissionPreset(
          'AGENT_PERMISSION_PRESET_TURBO',
          saveAsGlobal: false,
        );
        await Future<void>.delayed(Duration.zero);
        final fReview = ctrl.setPermissionPreset(
          'AGENT_PERMISSION_PRESET_REQUEST_REVIEW',
          saveAsGlobal: false,
        );
        await Future<void>.delayed(Duration.zero);

        // Second annotation RPC has not been sent while first is still in flight.
        expect(annCalls, 1);

        // Pre-send barrier must wait until the serialized chain finishes.
        var barrierDone = false;
        final barrier = ctrl.ensurePermissionSyncedForTest('conv-1');
        expect(barrier, isNotNull);
        final trackedBarrier = barrier!.then((_) => barrierDone = true);
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(barrierDone, isFalse);

        firstAnnGate.complete();
        await Future.wait([fTurbo, fReview, trackedBarrier]);

        expect(barrierDone, isTrue);
        expect(annOrder, [
          'AGENT_PERMISSION_PRESET_TURBO',
          'AGENT_PERMISSION_PRESET_REQUEST_REVIEW',
        ]);
        expect(
          ctrl.effectivePermissionPreset,
          'AGENT_PERMISSION_PRESET_REQUEST_REVIEW',
        );
      },
    );
  });

  group('Round 2 P1 #3: SSH switch Jetbox failure and partial global rollback', () {
    test(
      'failed JetboxWriteState on SSH switch leaves preset unconfirmed and blocks sendMessage',
      () async {
        final backend = _R2Backend();
        backend.handlers['JetboxWriteState'] = (service, _) async {
          if (service == _sshRemoteService) {
            return (ok: false, data: null, error: 'ssh_jetbox_readonly');
          }
          return (ok: true, data: const <String, dynamic>{}, error: null);
        };
        backend.handlers['StartCascade'] = (_, _) async =>
            (ok: true, data: {'cascadeId': 'ssh-c1'}, error: null);

        final ctrl = _R2Controller(backend: backend);
        addTearDown(ctrl.dispose);
        await ctrl.initialize();

        // Local global preset is Request Review.
        await ctrl.setPermissionPreset(
          'AGENT_PERMISSION_PRESET_REQUEST_REVIEW',
          saveAsGlobal: true,
        );

        // Switch to SSH remote whose JetboxWriteState fails.
        await ctrl.selectRemoteHost('rem-1');
        expect(ctrl.lastError, contains('ssh_jetbox_readonly'));

        backend.rpcCalls.clear();
        await ctrl.sendMessage('should be blocked');

        // SendUserCascadeMessage must NOT execute while SSH Jetbox failed,
        // and the unsent message is preserved in the queue.
        expect(
          backend.rpcCalls.where((c) => c.$2 == 'SendUserCascadeMessage'),
          isEmpty,
        );
        expect(ctrl.lastError, contains('ssh_jetbox_readonly'));
        expect(ctrl.queuedMessages, hasLength(1));

        // Once SSH Jetbox recovers, retrying reconciles permissions and sends.
        backend.handlers['JetboxWriteState'] = (_, _) async =>
            (ok: true, data: const <String, dynamic>{}, error: null);
        backend.rpcCalls.clear();
        await ctrl.sendQueuedMessageNow(ctrl.queuedMessages.single);
        expect(
          backend.rpcCalls.where((c) => c.$2 == 'SendUserCascadeMessage'),
          hasLength(1),
        );
      },
    );

    test(
      'partial global success compensates cloud UpdatePermissionSettings and blocks send if rollback also fails',
      () async {
        final backend = _R2Backend();
        final cloudPresets = <String>[];
        var failRollback = false;

        backend.handlers['UpdatePermissionSettings'] = (_, body) async {
          final preset = body['preset'] as String;
          cloudPresets.add(preset);
          if (failRollback && preset == 'AGENT_PERMISSION_PRESET_AUTO') {
            return (ok: false, data: null, error: 'cloud_rollback_failed');
          }
          return (ok: true, data: const <String, dynamic>{}, error: null);
        };
        backend.handlers['JetboxWriteState'] = (_, _) async =>
            (ok: false, data: null, error: 'jetbox_disk_full');

        final ctrl = _R2Controller(backend: backend);
        addTearDown(ctrl.dispose);
        await ctrl.initialize();
        await ctrl.selectConversation('conv-local');

        // Case 1: Cloud succeeds with Turbo, Jetbox fails -> cloud rolls back to AUTO.
        await ctrl.setPermissionPreset(
          'AGENT_PERMISSION_PRESET_TURBO',
          saveAsGlobal: true,
        );
        expect(cloudPresets, [
          'AGENT_PERMISSION_PRESET_TURBO',
          'AGENT_PERMISSION_PRESET_AUTO',
        ]);
        expect(ctrl.globalPermissionPreset, 'AGENT_PERMISSION_PRESET_AUTO');

        // Case 2: Cloud succeeds with Turbo, Jetbox fails, AND cloud rollback fails
        // -> stores diverged -> subsequent sendMessage must be blocked!
        cloudPresets.clear();
        failRollback = true;
        await ctrl.setPermissionPreset(
          'AGENT_PERMISSION_PRESET_TURBO',
          saveAsGlobal: true,
        );
        expect(cloudPresets, [
          'AGENT_PERMISSION_PRESET_TURBO',
          'AGENT_PERMISSION_PRESET_AUTO',
        ]);

        backend.rpcCalls.clear();
        await ctrl.sendMessage('blocked while out of sync');
        expect(
          backend.rpcCalls.where((c) => c.$2 == 'SendUserCascadeMessage'),
          isEmpty,
        );
      },
    );
  });

  group('Round 2 P1 #4: SSH save, local->SSH switch isolation, Cloud A->B download', () {
    test(
      'SSH open -> edit -> save reaches WriteFile without local FS false conflict',
      () async {
        final tmpDir = await Directory.systemTemp.createTemp('agy_ssh_save_');
        addTearDown(() => deleteTempDirWithRetry(tmpDir));
        // Create a local file at the SAME path with DIFFERENT content to prove
        // SSH save never inspects the local filesystem.
        final localDouble = File(
          '${tmpDir.path}${Platform.pathSeparator}config.yaml',
        );
        await localDouble.writeAsString('LOCAL CONTENT MUST BE IGNORED');
        final uri = Uri.file(localDouble.path).toString();

        var remoteContent = 'remote: v1';
        final writeCalls = <(String service, Map<String, dynamic> body)>[];
        final backend = _R2Backend();
        backend.handlers['ReadFile'] = (service, body) async {
          if (service == _sshRemoteService) {
            return (
              ok: true,
              data: {'content': base64.encode(utf8.encode(remoteContent))},
              error: null,
            );
          }
          return (ok: true, data: const <String, dynamic>{}, error: null);
        };
        backend.handlers['WriteFile'] = (service, body) async {
          writeCalls.add((service, body));
          remoteContent = body['content'] as String;
          return (ok: true, data: const <String, dynamic>{}, error: null);
        };

        final ctrl = _R2Controller(backend: backend);
        addTearDown(ctrl.dispose);
        await ctrl.initialize();
        await ctrl.selectRemoteHost('rem-1');

        await ctrl.openFile(uri);
        expect(ctrl.openedFileContent, 'remote: v1');
        expect(ctrl.openedFileReadOnly, isFalse);

        ctrl.updateOpenedFileContent('remote: v2');
        expect(ctrl.openedFileDirty, isTrue);

        await ctrl.saveOpenedFile();
        expect(ctrl.openedFileConflict, isNull);
        expect(writeCalls, hasLength(1));
        expect(writeCalls.single.$1, _sshRemoteService);
        expect(writeCalls.single.$2['content'], 'remote: v2');
        expect(ctrl.openedFileDirty, isFalse);
        expect(await localDouble.readAsString(), 'LOCAL CONTENT MUST BE IGNORED');
      },
    );

    test(
      'local dirty open -> switch to SSH closes preview, preserves local draft, and never writes to SSH',
      () async {
        final tmpDir = await Directory.systemTemp.createTemp('agy_loc_ssh_');
        addTearDown(() => deleteTempDirWithRetry(tmpDir));
        final localFile = File(
          '${tmpDir.path}${Platform.pathSeparator}notes.txt',
        );
        await localFile.writeAsString('local original');
        final uri = Uri.file(localFile.path).toString();

        final writeCalls = <(String service, Map<String, dynamic> body)>[];
        final backend = _R2Backend();
        backend.handlers['WriteFile'] = (service, body) async {
          writeCalls.add((service, body));
          return (ok: true, data: const <String, dynamic>{}, error: null);
        };

        final ctrl = _R2Controller(backend: backend);
        addTearDown(ctrl.dispose);
        await ctrl.initialize();

        await ctrl.openFile(uri);
        ctrl.updateOpenedFileContent('local dirty draft');
        expect(ctrl.openedFileDirty, isTrue);

        // Switch to SSH remote host.
        await ctrl.selectRemoteHost('rem-1');

        // Preview must close on host switch, preventing cross-host save.
        expect(ctrl.openedFileUri, isNull);
        await ctrl.saveOpenedFile();
        expect(writeCalls, isEmpty);

        // Switching back to local host restores the preserved local dirty draft.
        await ctrl.selectRemoteHost(null);
        await ctrl.openFile(uri);
        expect(ctrl.openedFileContent, 'local dirty draft');
        expect(ctrl.openedFileDirty, isTrue);
      },
    );

    test(
      'Cloud A file open -> switch to Cloud B -> download reads from captured Cloud A scope',
      () async {
        final backend = _R2Backend();
        final readConvIds = <String?>[];
        backend.handlers['GetAllCascadeTrajectories'] = (_, _) async => (
          ok: true,
          data: {
            'trajectorySummaries': {
              'cloud-A': {
                'summary': 'Cloud A',
                'isCloud': true,
                'trajectoryId': 't-A',
              },
              'cloud-B': {
                'summary': 'Cloud B',
                'isCloud': true,
                'trajectoryId': 't-B',
              },
            },
          },
          error: null,
        );
        backend.handlers['ReadFile'] = (_, body) async {
          final cid = body['conversationId']?.toString();
          readConvIds.add(cid);
          final text = cid == 'cloud-A' ? 'BYTES_FROM_A' : 'BYTES_FROM_B';
          return (
            ok: true,
            data: {'content': base64.encode(utf8.encode(text))},
            error: null,
          );
        };

        final ctrl = _R2Controller(backend: backend);
        addTearDown(ctrl.dispose);
        await ctrl.initialize();
        await ctrl.refreshConversations();

        const fileUri = 'file:///home/antigravity/report.bin';
        await ctrl.selectConversation('cloud-A');
        await ctrl.openFile(fileUri);

        // Switch active chat to Cloud B while Cloud A's preview stays open.
        await ctrl.selectConversation('cloud-B');
        readConvIds.clear();

        final tmpDir = await Directory.systemTemp.createTemp('agy_cloud_dl_');
        addTearDown(() => deleteTempDirWithRetry(tmpDir));
        final dest = '${tmpDir.path}${Platform.pathSeparator}report.bin';
        final dl = await ctrl.downloadRemoteFile(fileUri, dest);

        expect(dl.ok, isTrue, reason: dl.error);
        expect(readConvIds, ['cloud-A']);
        expect(await File(dest).readAsString(), 'BYTES_FROM_A');
      },
    );
  });

  group('Round 2 P2: ExpressiveSlidingToggle unknown/unset state', () {
    testWidgets(
      'unknown selected value hides sliding indicator pill and leaves Trusted/Untrusted unselected',
      (tester) async {
        String? tapped;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Center(
                child: ExpressiveSlidingToggle<String>(
                  expand: false,
                  selected: 'unknown',
                  onSelected: (v) => tapped = v,
                  options: const [
                    ExpressiveToggleOption(value: 'trusted', label: 'Trusted'),
                    ExpressiveToggleOption(
                      value: 'untrusted',
                      label: 'Untrusted',
                    ),
                  ],
                ),
              ),
            ),
          ),
        );

        // Sliding indicator uses Positioned.fill inside the toggle Stack; it
        // must be absent when no option matches `selected`.
        expect(
          find.descendant(
            of: find.byType(ExpressiveSlidingToggle<String>),
            matching: find.byType(Positioned),
          ),
          findsNothing,
        );

        final trustedText = tester.widget<Text>(find.text('Trusted'));
        final untrustedText = tester.widget<Text>(find.text('Untrusted'));
        expect(trustedText.style?.fontWeight, FontWeight.w500);
        expect(untrustedText.style?.fontWeight, FontWeight.w500);
        expect(trustedText.style?.color, untrustedText.style?.color);

        // Tapping Untrusted fires callback with 'untrusted'.
        await tester.tap(find.text('Untrusted'));
        await tester.pump();
        expect(tapped, 'untrusted');
      },
    );
  });
}
