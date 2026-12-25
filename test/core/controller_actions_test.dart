import 'dart:io';

import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/updates/discovery.dart'
    show languageServerBinaryName;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _ActionController extends HermeticTestController {
  _ActionController({required super.backend, super.managedBackendsDir});

  void seedProjects(List<ProjectItem> projects, {ProjectItem? draft}) {
    conversationState.projects = projects;
    conversationState.draftProject = draft;
  }

  Future<void> refreshLocalBackends() =>
      backendUpdates.refreshLocalBackendsState();

  void allowStubBackendVerification() {
    backendUpdates.debugVerifyInstalledBackend = (_) async {};
  }
}

class _ActionBackend extends FakeNativeBackend {
  _ActionBackend({String? initialWorkspace, ClientSettings? initialSettings})
    : super(
        serverState: 'running',
        supportsEventWakeup: true,
        initialSettings:
            initialSettings ??
            ClientSettings(
              autoStartServer: false,
              activeWorkspaceUri: initialWorkspace == null
                  ? null
                  : pathToFileUri(initialWorkspace),
            ),
      );

  final rpcCalls = <({String method, Map<String, dynamic> body})>[];
  Map<String, dynamic> Function(String method, Map<String, dynamic> body)?
  onRpc;

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    rpcCalls.add((method: method, body: Map<String, dynamic>.from(body)));
    try {
      final data = onRpc?.call(method, body) ?? const <String, dynamic>{};
      enqueueEvent(
        CoreEvent(
          type: 'rpcResult',
          raw: {'requestId': requestId, 'ok': true, 'data': data},
        ),
      );
    } catch (e) {
      enqueueEvent(
        CoreEvent(
          type: 'rpcResult',
          raw: {'requestId': requestId, 'ok': false, 'error': '$e'},
        ),
      );
    }
  }
}

void _runGit(String cwd, List<String> args) {
  final res = Process.runSync(
    'git',
    args,
    workingDirectory: cwd,
    environment: {
      ...hermeticGitEnvironment,
      'GIT_AUTHOR_NAME': 'Test',
      'GIT_AUTHOR_EMAIL': 'test@example.com',
      'GIT_COMMITTER_NAME': 'Test',
      'GIT_COMMITTER_EMAIL': 'test@example.com',
    },
  );
  if (res.exitCode != 0) {
    fail('git ${args.join(' ')} failed: ${res.stdout}\n${res.stderr}');
  }
}

void main() {
  test('submitAuthCode trims code and refreshes auth and models', () async {
    final backend = _ActionBackend();
    backend.onRpc = (method, body) {
      if (method == 'GetUserStatus') {
        return {
          'userStatus': {'email': 'dev@example.com', 'name': 'Dev'},
        };
      }
      if (method == 'GetCascadeModelConfigData') {
        return {
          'clientModelConfigs': [
            {
              'label': 'Model A',
              'modelOrAlias': {'model': 'model-a'},
            },
          ],
        };
      }
      return const {};
    };
    final ctrl = createHermeticController(backend: backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();

    await ctrl.submitAuthCode('  auth-code-123  ');

    final submitCall = backend.rpcCalls.firstWhere(
      (c) => c.method == 'SubmitLoginAuthCode',
    );
    expect(submitCall.body['authCode'], 'auth-code-123');
    expect(
      backend.rpcCalls.any((c) => c.method == 'GetUserStatus'),
      isTrue,
    );
    expect(
      backend.rpcCalls.any((c) => c.method == 'GetCascadeModelConfigData'),
      isTrue,
    );
    expect(ctrl.lastError, isNull);
  });

  test('forkConversation refreshes list and selects the new conversation', () async {
    final backend = _ActionBackend();
    backend.onRpc = (method, body) {
      if (method == 'ForkConversation') {
        return {'cascadeId': 'forked-2'};
      }
      if (method == 'GetAllCascadeTrajectories') {
        return {
          'trajectorySummaries': {
            'orig-1': {'summary': 'Original', 'stepCount': 2},
            'forked-2': {'summary': 'Forked', 'stepCount': 2},
          },
        };
      }
      if (method == 'GetCascadeTrajectory') {
        return {'trajectoryId': 'traj-${body['cascadeId']}'};
      }
      return const {};
    };
    final ctrl = createHermeticController(backend: backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();

    await ctrl.forkConversation('orig-1');

    final forkCall = backend.rpcCalls.firstWhere(
      (c) => c.method == 'ForkConversation',
    );
    expect(forkCall.body['cascadeId'], 'orig-1');
    expect(ctrl.activeCascadeId, 'forked-2');
    expect(
      backend.rpcCalls.any((c) => c.method == 'GetAllCascadeTrajectories'),
      isTrue,
    );
  });

  test('deleteProject removes project, clears matching draft, and handles errors', () async {
    var shouldFail = false;
    final serverProjects = <String, Map<String, dynamic>>{
      'proj-1': {'id': 'proj-1', 'name': 'Alpha'},
      'proj-2': {'id': 'proj-2', 'name': 'Beta'},
    };
    final backend = _ActionBackend();
    backend.onRpc = (method, body) {
      if (method == 'ListProjects') {
        return {
          'projectIds': body['backend'] == null
              ? serverProjects.keys.toList()
              : const <String>[],
        };
      }
      if (method == 'ReadProjects') {
        final ids = (body['ids'] as List<dynamic>? ?? const []).cast<String>();
        return {
          'projects': [
            for (final id in ids) ?serverProjects[id],
          ],
        };
      }
      if (method == 'DeleteProject') {
        if (shouldFail) throw StateError('denied');
        serverProjects.remove(body['id']);
        return const {};
      }
      return const {};
    };
    final ctrl = _ActionController(backend: backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    ctrl.seedProjects(
      const [
        ProjectItem(id: 'proj-1', name: 'Alpha'),
        ProjectItem(id: 'proj-2', name: 'Beta'),
      ],
      draft: const ProjectItem(id: 'proj-1', name: 'Alpha'),
    );

    final ok = await ctrl.deleteProject('proj-1');
    expect(ok, isTrue);
    expect(ctrl.projects.map((p) => p.id), ['proj-2']);
    expect(ctrl.draftProject, isNull);
    expect(
      backend.rpcCalls.any(
        (c) => c.method == 'DeleteProject' && c.body['id'] == 'proj-1',
      ),
      isTrue,
    );

    shouldFail = true;
    final failed = await ctrl.deleteProject('proj-2');
    expect(failed, isFalse);
    expect(ctrl.projects.map((p) => p.id), ['proj-2']);
    expect(ctrl.lastError, contains('denied'));
  });

  test('gitPush, gitStashPush, and gitStashPop operate on a hermetic repo', () async {
    final tmp = Directory.systemTemp.createTempSync('agy-dt12-git-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final remote = Directory(p.join(tmp.path, 'remote.git'))..createSync();
    final repo = Directory(p.join(tmp.path, 'repo'))..createSync();

    _runGit(remote.path, ['init', '--bare', '-b', 'main']);
    _runGit(repo.path, ['init', '-b', 'main']);
    File(p.join(repo.path, 'note.txt')).writeAsStringSync('v1\n');
    _runGit(repo.path, ['add', 'note.txt']);
    _runGit(repo.path, ['commit', '-m', 'init']);
    _runGit(repo.path, ['remote', 'add', 'origin', remote.path]);
    _runGit(repo.path, ['push', '-u', 'origin', 'main']);

    final backend = _ActionBackend(initialWorkspace: repo.path);
    final ctrl = createHermeticController(backend: backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();

    File(p.join(repo.path, 'note.txt')).writeAsStringSync('v2\n');
    _runGit(repo.path, ['add', 'note.txt']);
    _runGit(repo.path, ['commit', '-m', 'second']);

    final pushRes = await ctrl.gitPush();
    expect(pushRes.ok, isTrue, reason: pushRes.output);
    final remoteLog = Process.runSync(
      'git',
      ['log', '--oneline', '-n', '1'],
      workingDirectory: remote.path,
      environment: hermeticGitEnvironment,
    );
    expect(remoteLog.stdout.toString(), contains('second'));

    final noteFile = File(p.join(repo.path, 'note.txt'));
    noteFile.writeAsStringSync('wip-change\n');
    final stashPush = await ctrl.gitStashPush('save wip');
    expect(stashPush.ok, isTrue, reason: stashPush.output);
    expect(noteFile.readAsStringSync(), 'v2\n');

    final stashPop = await ctrl.gitStashPop();
    expect(stashPop.ok, isTrue, reason: stashPop.output);
    expect(noteFile.readAsStringSync(), 'wip-change\n');
  });

  test('installAndSwitchBackendVersion switches directly to an installed managed version', () async {
    final root = Directory.systemTemp.createTempSync('agy-dt12-backend-');
    addTearDown(() => root.deleteSync(recursive: true));
    final binName = languageServerBinaryName();
    final v1Dir = Directory(p.join(root.path, '1.0.0'))..createSync();
    File(p.join(v1Dir.path, 'version.txt')).writeAsStringSync('1.0.0');
    final v1Bin = File(p.join(v1Dir.path, binName))..writeAsStringSync('bin-1');
    final v2Dir = Directory(p.join(root.path, '2.0.0'))..createSync();
    File(p.join(v2Dir.path, 'version.txt')).writeAsStringSync('2.0.0');
    final v2Bin = File(p.join(v2Dir.path, binName))..writeAsStringSync('bin-2');

    final backend = _ActionBackend(
      initialSettings: ClientSettings(
        autoStartServer: false,
        languageServerPath: v1Bin.path,
        managedBackendsDir: root.path,
      ),
    );
    final ctrl = _ActionController(
      backend: backend,
      managedBackendsDir: root.path,
    );
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    ctrl.allowStubBackendVerification();
    await ctrl.refreshLocalBackends();

    await ctrl.installAndSwitchBackendVersion(
      const HubReleaseInfo(version: '2.0.0', executionId: 'exec-2'),
    );

    expect(ctrl.activeBackendBinaryPath, v2Bin.path);
    expect(ctrl.backendUpdateStatus.currentVersion, '2.0.0');
    expect(ctrl.applyingBackendUpdate, isFalse);
  });

  test('FakeNativeBackend.saveClientSettingsChanges merges recentWorkspaces and accounts', () {
    const base = ClientSettings(
      recentWorkspaces: ['file:///a', 'file:///b'],
      accounts: [
        AccountProfile(id: 'default', appDataDir: 'antigravity', label: 'Base'),
        AccountProfile(id: 'acc2', appDataDir: 'acc2', label: 'Old'),
      ],
    );
    final backend = FakeNativeBackend(
      initialSettings: base.copyWith(
        recentWorkspaces: ['file:///disk', 'file:///a', 'file:///b'],
        accounts: const [
          AccountProfile(
            id: 'default',
            appDataDir: 'antigravity',
            label: 'Base',
            email: 'disk@example.com',
          ),
          AccountProfile(id: 'acc2', appDataDir: 'acc2', label: 'Old'),
          AccountProfile(id: 'acc3', appDataDir: 'acc3', label: 'DiskOnly'),
        ],
      ),
    );

    final merged = backend.saveClientSettingsChanges(
      base,
      base.copyWith(
        recentWorkspaces: ['file:///local', 'file:///a'],
        accounts: const [
          AccountProfile(
            id: 'default',
            appDataDir: 'antigravity',
            label: 'LocalLabel',
          ),
          AccountProfile(id: 'acc2', appDataDir: 'acc2', label: 'Old'),
        ],
      ),
    );

    expect(
      merged.recentWorkspaces,
      ['file:///local', 'file:///disk', 'file:///a'],
    );
    expect(merged.accounts.map((a) => a.id), ['default', 'acc2', 'acc3']);
    final defaultAcc = merged.accounts.firstWhere((a) => a.id == 'default');
    expect(defaultAcc.label, 'LocalLabel');
    expect(defaultAcc.email, 'disk@example.com');
  });

  test('FakeNativeBackend startServerAsync transitions starting -> running on poll and drops stale running after stop', () async {
    final backend = FakeNativeBackend(
      serverState: 'stopped',
      supportsEventWakeup: false,
      initialSettings: const ClientSettings(autoStartServer: false),
    );
    final ctrl = createHermeticController(backend: backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();

    ctrl.startServer();
    expect(ctrl.serverStatus.state, 'starting');
    expect(backend.serverState, 'starting');

    await pumpUntil(() => ctrl.serverStatus.isRunning);
    expect(ctrl.serverStatus.state, 'running');
    expect(ctrl.serverStatus.port, 7671);
    expect(ctrl.serverStatus.pid, 4242);
    expect(backend.serverState, 'running');

    // Calling stopServer before polling drops the queued stale 'running' event.
    ctrl.stopServer();
    expect(ctrl.serverStatus.state, 'stopped');
    backend.pollEvents();
    ctrl.startServer();
    expect(ctrl.serverStatus.state, 'starting');
    ctrl.stopServer();
    expect(ctrl.serverStatus.state, 'stopped');

    final drained = backend.pollEvents();
    expect(drained.map((e) => e.raw).toList(), isEmpty);
    expect(backend.serverState, 'stopped');
    expect(ctrl.serverStatus.state, 'stopped');
  });
}
