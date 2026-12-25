import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/controllers/settings.dart';
import 'package:agy_client/core/models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _LowAuditBackend extends FakeNativeBackend {
  _LowAuditBackend({
    super.serverState = 'running',
    super.initialSettings,
    super.nativeLoaded = false,
  }) : super(supportsEventWakeup: true);

  int settingsReads = 0;
  final Map<String, ({bool ok, String? error, String? code, Map<String, dynamic>? data})>
  responses = {};
  final List<({String requestId, String service, String method})> rpcs = [];
  String? connectStreamId;

  @override
  ClientSettings getClientSettings() {
    settingsReads++;
    return super.getClientSettings();
  }

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    rpcs.add((requestId: requestId, service: service, method: method));
    final scripted = responses[method];
    if (scripted != null && !scripted.ok) {
      enqueueEvent(
        CoreEvent(
          type: 'rpcResult',
          raw: {
            'type': 'rpcResult',
            'requestId': requestId,
            'ok': false,
            'error': scripted.error,
            if (scripted.code != null) 'code': scripted.code,
          },
        ),
      );
      return;
    }
    enqueueEvent(
      CoreEvent(
        type: 'rpcResult',
        raw: {
          'type': 'rpcResult',
          'requestId': requestId,
          'ok': true,
          'data': scripted?.data ?? <String, dynamic>{},
        },
      ),
    );
  }

  @override
  void startStream(
    String streamId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    if (service == kRemotingService && method == 'ConnectRemote') {
      connectStreamId = streamId;
    }
  }

  void emitRemotePayload(String streamId, Map<String, dynamic> payload) {
    enqueueEvent(
      CoreEvent(
        type: 'streamMessage',
        raw: {'streamId': streamId, 'payload': payload},
      ),
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'external settings change during a write is reloaded after the drain',
    (tester) async {
      final directory = Directory.systemTemp.createTempSync(
        'agy-audit-ac15-',
      );
      addTearDown(() => directory.deleteSync(recursive: true));
      const active = AccountProfile(
        id: 'existing',
        appDataDir: 'antigravity',
        isolated: true,
        email: 'existing@example.com',
      );
      final backend = _LowAuditBackend(
        serverState: 'stopped',
        nativeLoaded: true,
        initialSettings: const ClientSettings(
          autoStartServer: false,
          activeAccountId: 'existing',
          activeWorkspaceUri: 'file:///local',
          accounts: [active],
          themeMode: 'light',
          notifyTaskComplete: true,
        ),
      );
      final controller = HermeticTestController(
        backend: backend,
        geminiConfigFile: File(p.join(directory.path, 'config.json')),
        watchSettings: true,
      );
      final watcher = StreamController<FileSystemEvent>.broadcast();
      addTearDown(watcher.close);
      controller.debugSettingsWatcher = (_) => watcher.stream;
      final writeGate = Completer<ClientSettings>();
      controller.debugPersistClientSettings = (_, _) => writeGate.future;

      await controller.initialize(dataDir: directory.path);
      try {
        final readsBefore = backend.settingsReads;

        controller.updateClientSettings(
          controller.settings.copyWith(codeFontSize: 15.0),
        );
        await tester.pump();

        // Simulate a second window saving while the first write is still in flight.
        backend.saveClientSettings(
          const ClientSettings(
            autoStartServer: false,
            activeWorkspaceUri: 'file:///other',
            accounts: [active],
            themeMode: 'dark',
            notifyTaskComplete: false,
            codeFontSize: 15.0,
          ),
        );
        watcher.add(
          FileSystemModifyEvent(
            p.join(directory.path, 'client_settings.json'),
            false,
            false,
          ),
        );
        await tester.pump(const Duration(milliseconds: 300));
        expect(backend.settingsReads, readsBefore);

        // First write returns the snapshot read before the external change.
        writeGate.complete(
          const ClientSettings(
            autoStartServer: false,
            activeAccountId: 'existing',
            activeWorkspaceUri: 'file:///local',
            accounts: [active],
            themeMode: 'light',
            notifyTaskComplete: true,
            codeFontSize: 15.0,
          ),
        );
        await tester.pump();
        await tester.pump();

        expect(backend.settingsReads, greaterThan(readsBefore));
        expect(controller.settings.themeMode, 'dark');
        expect(controller.settings.notifyTaskComplete, isFalse);
        expect(controller.settings.codeFontSize, 15.0);
        expect(controller.activeAccount.id, 'existing');
        expect(controller.settings.activeWorkspaceUri, 'file:///local');
      } finally {
        controller.dispose();
      }
    },
  );

  test('gemini config under a symlinked home can be saved', () {
    final temp = Directory.systemTemp.createTempSync('agy-audit-ac16-');
    addTearDown(() => temp.deleteSync(recursive: true));

    final realHome = Directory(p.join(temp.path, 'real_home'))..createSync();
    final symlinkHome = Link(p.join(temp.path, 'home_link'))
      ..createSync(realHome.path);
    final outside = Directory(p.join(temp.path, 'outside'))..createSync();

    // 1. Symlinked HOME with missing .gemini/config directories succeeds.
    final underSymlinkHome = File(
      p.join(symlinkHome.path, '.gemini', 'config', 'config.json'),
    );
    SettingsController.editGeminiConfig(
      underSymlinkHome,
      (root) => root['userSettings'] = {'useAiCredits': true},
      homeDir: symlinkHome.path,
    );
    expect(
      jsonDecode(
        File(
          p.join(realHome.path, '.gemini', 'config', 'config.json'),
        ).readAsStringSync(),
      ),
      {
        'userSettings': {'useAiCredits': true},
      },
    );

    // 2. Symlinked ~/.gemini pointing inside canonical HOME succeeds.
    final dotfilesHome = Directory(p.join(temp.path, 'dotfiles_home'))
      ..createSync();
    final dotfilesGemini = Directory(
      p.join(dotfilesHome.path, 'dotfiles', 'gemini'),
    )..createSync(recursive: true);
    Link(p.join(dotfilesHome.path, '.gemini')).createSync(dotfilesGemini.path);
    final inHomeDotfiles = File(
      p.join(dotfilesHome.path, '.gemini', 'config', 'config.json'),
    );
    SettingsController.editGeminiConfig(
      inHomeDotfiles,
      (root) => root['userSettings'] = {'enableTerminalSandbox': true},
      homeDir: dotfilesHome.path,
    );
    expect(
      jsonDecode(
        File(
          p.join(dotfilesGemini.path, 'config', 'config.json'),
        ).readAsStringSync(),
      ),
      {
        'userSettings': {'enableTerminalSandbox': true},
      },
    );

    // 3. Symlinked config.json inside HOME is rejected.
    final targetInside = File(p.join(realHome.path, 'target.json'))
      ..writeAsStringSync('{}');
    final linkFile = File(p.join(realHome.path, 'linked.json'));
    Link(linkFile.path).createSync(targetInside.path);
    expect(
      () => SettingsController.editGeminiConfig(
        linkFile,
        (root) => root['bad'] = true,
        homeDir: symlinkHome.path,
      ),
      throwsA(isA<FileSystemException>()),
    );

    // 4. Symlinked config.json.lock inside HOME is rejected.
    final lockedFile = File(
      p.join(realHome.path, '.gemini', 'config', 'locked.json'),
    );
    final lockTarget = File(p.join(realHome.path, 'lock_target'))
      ..writeAsStringSync('');
    Link('${lockedFile.path}.lock').createSync(lockTarget.path);
    expect(
      () => SettingsController.editGeminiConfig(
        lockedFile,
        (root) => root['bad'] = true,
        homeDir: symlinkHome.path,
      ),
      throwsA(isA<FileSystemException>()),
    );

    // 5. Parent symlink escaping canonical HOME is rejected.
    final escapingHome = Directory(p.join(temp.path, 'escaping_home'))
      ..createSync();
    Link(p.join(escapingHome.path, '.gemini')).createSync(outside.path);
    final escapingFile = File(
      p.join(escapingHome.path, '.gemini', 'config', 'config.json'),
    );
    expect(
      () => SettingsController.editGeminiConfig(
        escapingFile,
        (root) => root['bad'] = true,
        homeDir: escapingHome.path,
      ),
      throwsA(isA<FileSystemException>()),
    );

    // 6. Non-existent traversal escaping HOME via .. is rejected.
    final traversalFile = File(
      p.join(symlinkHome.path, 'missing', '..', '..', 'outside', 'config.json'),
    );
    expect(
      () => SettingsController.editGeminiConfig(
        traversalFile,
        (root) => root['bad'] = true,
        homeDir: symlinkHome.path,
      ),
      throwsA(isA<FileSystemException>()),
    );

    // 7. Dangling symlink parent is rejected.
    final danglingHome = Directory(p.join(temp.path, 'dangling_home'))
      ..createSync();
    Link(p.join(danglingHome.path, '.gemini'))
        .createSync(p.join(temp.path, 'does_not_exist'));
    expect(
      () => SettingsController.editGeminiConfig(
        File(p.join(danglingHome.path, '.gemini', 'config', 'config.json')),
        (root) => root['bad'] = true,
        homeDir: danglingHome.path,
      ),
      throwsA(isA<FileSystemException>()),
    );
  });

  test('ssh aliases with underscore are accepted', () {
    expect(normalizeSshMultiHop('my_server'), 'ssh://my_server');
    expect(normalizeSshMultiHop('user@my_host'), 'ssh://user@my_host');
    expect(
      normalizeSshMultiHop('user_1@my_host_2:2222'),
      'ssh://user_1@my_host_2:2222',
    );
    expect(
      parseAutodetectedSshConfigHosts('Host my_server prod-db'),
      ['my_server', 'prod-db'],
    );

    // Flag-injection and control-char protections remain enforced.
    expect(normalizeSshMultiHop('-oProxyCommand=id'), isNull);
    expect(normalizeSshMultiHop('user@-my_host'), isNull);
    expect(normalizeSshMultiHop('my_server\nwhoami'), isNull);
    expect(normalizeSshMultiHop('my_server\x00'), isNull);
    expect(normalizeSshMultiHop('my_server/path'), isNull);
    expect(normalizeSshMultiHop('my_server:0'), isNull);
    expect(normalizeSshMultiHop('my_server:70000'), isNull);
  });

  test('user-facing errors drop Bad state prefix and format timeouts', () async {
    expect(userMessage(StateError('Server exploded')), 'Server exploded');
    expect(
      userMessage(
        TimeoutException('RPC Login timed out', const Duration(minutes: 10)),
      ),
      'RPC Login timed out (10m)',
    );
    expect(
      userMessage(
        TimeoutException('RPC List timed out', const Duration(seconds: 30)),
      ),
      'RPC List timed out (30s)',
    );
    expect(
      userMessage(TimeoutException(null, const Duration(milliseconds: 250))),
      'Timed out (250ms)',
    );

    expect(isCancelledError(const RpcCancelledException()), isTrue);
    expect(
      isCancelledError(
        const RpcError('rpc error (canceled): context canceled', code: 'canceled'),
      ),
      isTrue,
    );
    expect(
      isCancelledError(
        const RpcError('rpc error (cancelled): aborted', code: 'cancelled'),
      ),
      isTrue,
    );
    expect(
      isCancelledError(
        const RpcError(
          'rpc error (internal): failed to cancel previous session',
          code: 'internal',
        ),
      ),
      isFalse,
    );
    expect(
      isCancelledError(StateError('Cannot cancel oauth token right now')),
      isFalse,
    );

    final backend = _LowAuditBackend();
    final ctrl = createHermeticController(backend: backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();

    // Cancelled RPC by protocol code is suppressed.
    backend.responses['Login'] = (
      ok: false,
      error: 'rpc error (canceled): context canceled',
      code: null,
      data: null,
    );
    await ctrl.startLogin();
    await pumpUntil(() => !ctrl.loginInProgress);
    expect(ctrl.lastError, isNull);

    // Explicit cancellation code is suppressed regardless of error wording.
    backend.responses['Login'] = (
      ok: false,
      error: 'Aborted by user',
      code: 'CANCELLED',
      data: null,
    );
    await ctrl.startLogin();
    await pumpUntil(() => !ctrl.loginInProgress);
    expect(ctrl.lastError, isNull);

    // Non-cancel error whose message merely contains "cancel" must be shown.
    backend.responses['Login'] = (
      ok: false,
      error: 'rpc error (internal): Failed to cancel previous OAuth session',
      code: null,
      data: null,
    );
    await ctrl.startLogin();
    await pumpUntil(() => !ctrl.loginInProgress);
    expect(
      ctrl.lastError,
      'rpc error (internal): Failed to cancel previous OAuth session',
    );
    expect(ctrl.lastError, isNot(startsWith('Bad state:')));

    backend.responses['Login'] = (
      ok: false,
      error: 'Login failed: user already cancelled earlier',
      code: null,
      data: null,
    );
    await ctrl.startLogin();
    await pumpUntil(() => !ctrl.loginInProgress);
    expect(ctrl.lastError, 'Login failed: user already cancelled earlier');

    // submitAuthCode and logout drop "Bad state: " prefix.
    backend.responses['SubmitLoginAuthCode'] = (
      ok: false,
      error: 'Invalid auth code',
      code: null,
      data: null,
    );
    await ctrl.submitAuthCode('bad');
    expect(ctrl.lastError, 'Invalid auth code');

    backend.responses['AuthLogout'] = (
      ok: false,
      error: 'Logout rejected',
      code: null,
      data: null,
    );
    await ctrl.logout();
    expect(ctrl.lastError, 'Logout rejected');

    // Terminal controller drops "Bad state: " prefix.
    backend.responses['CreateTerminal'] = (
      ok: false,
      error: 'PTY limit reached',
      code: null,
      data: null,
    );
    await ctrl.createTerminal();
    expect(ctrl.lastError, 'PTY limit reached');

    // Preferences controller drops "Bad state: " prefix.
    backend.responses['UpdatePermissionSettings'] = (
      ok: false,
      error: 'Permission denied by policy',
      code: null,
      data: null,
    );
    await ctrl.setPermissionPreset(
      'AGENT_PERMISSION_PRESET_AUTO',
      saveAsGlobal: true,
    );
    expect(
      ctrl.lastError,
      'Failed to save permission preset: Permission denied by policy',
    );

    // Remote prompt error drops "Bad state: " prefix.
    final connecting = ctrl.connectRemote('my_server');
    final stream = backend.connectStreamId!;
    backend.emitRemotePayload(stream, {
      'remoteId': 'rem-1',
      'prompt': {'message': 'Password:', 'isSecret': true},
    });
    await ctrl.rpc('EventBarrier');
    backend.responses['RespondToPrompt'] = (
      ok: false,
      error: 'Prompt expired',
      code: null,
      data: null,
    );
    expect(await ctrl.respondToRemotePrompt('secret'), isFalse);
    expect(ctrl.remoteConnectError, 'Prompt response failed: Prompt expired');
    ctrl.cancelRemoteConnect();
    expect((await connecting).ok, isFalse);

    // completeRpc surfaces RpcCancelledException / RpcError directly.
    backend.responses['ProbeCancel'] = (
      ok: false,
      error: 'rpc error (canceled): stopped',
      code: null,
      data: null,
    );
    Object? cancelledErr;
    try {
      await ctrl.rpc('ProbeCancel');
    } catch (e) {
      cancelledErr = e;
    }
    expect(cancelledErr, isA<RpcCancelledException>());
  });

  test('non-file uris in project resources stay as is', () {
    final project = ProjectItem.fromJson({
      'id': 'proj-1',
      'name': 'Remote Project',
      'projectResources': {
        'items': [
          {'uri': 'https://github.com/org/repo'},
          {'workspaceUri': 'vscode-remote://ssh-remote+my_host/home/dev/app'},
          {'uri': 'file:///home/dev/local'},
          {'path': '/home/dev/plain'},
          {'path': r'C:\Users\dev\repo'},
          {'path': 'C:/Users/dev/repo2'},
        ],
      },
    });

    expect(project.workspaceUris, [
      'https://github.com/org/repo',
      'vscode-remote://ssh-remote+my_host/home/dev/app',
      'file:///home/dev/local',
      pathToFileUri('/home/dev/plain'),
      pathToFileUri(r'C:\Users\dev\repo'),
      pathToFileUri('C:/Users/dev/repo2'),
    ]);
  });
}
