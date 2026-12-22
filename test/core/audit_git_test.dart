import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/services/git_process.dart';
import 'package:agy_client/ui/pages/inspector/git.dart';
import 'package:agy_client/ui/pages/inspector/git_actions.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _Backend extends FakeNativeBackend {
  _Backend(Directory repo)
    : super(
        nativeLoaded: false,
        serverState: 'running',
        supportsEventWakeup: true,
        initialSettings: ClientSettings(
          activeWorkspaceUri: repo.uri.toString(),
          autoStartServer: false,
        ),
      );

  final rpcMethods = <String>[];
  Map<String, Object> commitReply = const {};

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    rpcMethods.add(method);
    enqueueEvent(
      CoreEvent(
        type: 'rpcResult',
        raw: {
          'type': 'rpcResult',
          'requestId': requestId,
          'ok': true,
          'data': method == 'GitCommit' ? commitReply : const {},
        },
      ),
    );
  }
}

class _Controller extends HermeticTestController {
  _Controller(_Backend backend, this.home) : super(backend: backend);

  final Directory home;
  VcsState? testVcsState;
  List<({String name, bool isCurrent})>? testBranches;

  @override
  VcsState get vcsState => testVcsState ?? super.vcsState;

  @override
  Future<List<({String name, bool isCurrent})>> gitListBranches() async =>
      testBranches ?? await super.gitListBranches();

  @override
  Future<List<({String hash, String subject, String author, String when})>>
  gitLog({int limit = 20}) async {
    if (testVcsState != null) return const [];
    return super.gitLog(limit: limit);
  }

  @override
  Map<String, String> get gitEnvironment => {
    ...super.gitEnvironment,
    'HOME': home.path,
    'XDG_CONFIG_HOME': home.path,
  };

  @override
  Future<void> refreshWslDistros() async {}
}

class _FakeProcess extends Fake implements Process {
  _FakeProcess({String out = '', String err = '', int code = 0})
    : stdout = Stream.value(utf8.encode(out)),
      stderr = Stream.value(utf8.encode(err)),
      exitCode = Future.value(code);

  @override
  final Stream<List<int>> stdout;
  @override
  final Stream<List<int>> stderr;
  @override
  final Future<int> exitCode;
  @override
  int get pid => 1;
}

class _HangingProcess extends Fake implements Process {
  final output = StreamController<List<int>>.broadcast();
  final errors = StreamController<List<int>>.broadcast();
  final _exited = Completer<int>();
  ProcessSignal? killedWith;

  @override
  Stream<List<int>> get stdout => output.stream;
  @override
  Stream<List<int>> get stderr => errors.stream;
  @override
  Future<int> get exitCode => _exited.future;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    killedWith = signal;
    _exited.complete(-9);
    return true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory repo;
  late Directory home;
  late _Backend backend;
  late _Controller ctrl;

  Future<void> git(List<String> args) async {
    final result = await Process.run(
      'git',
      ['-c', 'core.hooksPath=/dev/null', ...args],
      workingDirectory: repo.path,
      environment: ctrl.gitEnvironment,
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    );
    expect(result.exitCode, 0, reason: result.stderr.toString());
  }

  setUp(() async {
    final root = await Directory.systemTemp.createTemp('agy-audit-git-');
    addTearDown(() => root.delete(recursive: true));
    repo = await Directory(p.join(root.path, 'repo')).create();
    home = await Directory(p.join(root.path, 'home')).create();
    backend = _Backend(repo);
    ctrl = _Controller(backend, home);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.openWorkspace(repo.path);
  });

  Future<File> prepareRepo() async {
    await git(['init', '--quiet', '--initial-branch=main', '--template=']);
    final file = File(p.join(repo.path, 'docs', 'a.txt'));
    await file.create(recursive: true);
    await file.writeAsString('base');
    await git(['add', '--', 'docs/a.txt']);
    await git([
      '-c',
      'user.name=Test',
      '-c',
      'user.email=test@example.invalid',
      '-c',
      'commit.gpgsign=false',
      'commit',
      '--quiet',
      '-m',
      'base',
    ]);
    return file;
  }

  test(
    'checkout of a deleted branch never restores a same-named directory',
    () async {
      final file = await prepareRepo();
      await git(['branch', 'docs']);
      await git(['branch', '-d', '--', 'docs']);
      await file.writeAsString('uncommitted user work');

      final result = await ctrl.gitCheckoutBranch('docs');
      expect(
        (result.ok, await file.readAsString()),
        (false, 'uncommitted user work'),
        reason: result.output,
      );
    },
  );

  test('git output with cyrillic branch decodes as utf8', () async {
    await prepareRepo();
    await git(['branch', 'фича']);
    final realBranches = await ctrl.gitListBranches();
    expect(realBranches.map((branch) => branch.name), contains('фича'));

    final branches = await withGitProcessStarter(ctrl.gitListBranches, (
      executable,
      args, {
      workingDirectory,
      environment,
    }) async {
      expect(executable, 'git');
      return _FakeProcess(
        out: '*|фича\n',
        err: 'warning:  |stderr is not a branch\n',
      );
    });
    expect(branches, [(name: 'фича', isCurrent: true)]);
  });

  test('git never waits for a terminal prompt', () async {
    final launches =
        <({List<String> args, Map<String, String>? environment})>[];
    final result = await withGitProcessStarter(
      () => ctrl.gitPush().timeout(const Duration(seconds: 20)),
      (executable, args, {workingDirectory, environment}) async {
        expect(executable, 'git');
        expect(p.normalize(workingDirectory!), repo.path);
        launches.add((args: args, environment: environment));
        if (args.contains('config')) return _FakeProcess(code: 1);
        expect(args.last, 'push');
        return _FakeProcess(code: 1, err: 'synthetic authentication failure');
      },
    );
    expect(result, (ok: false, output: 'synthetic authentication failure'));
    expect(launches.last.environment, containsPair('GIT_TERMINAL_PROMPT', '0'));
    expect(
      launches.last.args,
      contains('core.sshCommand=ssh -o BatchMode=yes'),
    );
  });

  test('fsmonitor hook in repo config is not executed', () async {
    final launches = <List<String>>[];
    await withGitProcessStarter(ctrl.gitStashList, (
      executable,
      args, {
      workingDirectory,
      environment,
    }) async {
      expect(executable, 'git');
      expect(p.normalize(workingDirectory!), repo.path);
      launches.add(args);
      return _FakeProcess();
    });
    expect(launches.single.take(4), [
      '-c',
      'core.fsmonitor=false',
      '-c',
      'core.hooksPath=/dev/null',
    ]);
  });

  test('network Git preserves a configured SSH command', () async {
    final launches = <List<String>>[];
    final result = await withGitProcessStarter(ctrl.gitFetch, (
      executable,
      args, {
      workingDirectory,
      environment,
    }) async {
      expect(executable, 'git');
      launches.add(args);
      return args.contains('config')
          ? _FakeProcess(out: 'synthetic custom SSH command\n')
          : _FakeProcess();
    });

    expect(result.ok, isTrue);
    expect(launches.first.skip(4), ['config', '--get', 'core.sshCommand']);
    expect(launches.last.skip(4), ['fetch', '--all', '--prune']);
    expect(
      launches.last,
      isNot(contains('core.sshCommand=ssh -o BatchMode=yes')),
    );
  });

  test('network Git preserves the GIT_SSH launcher', () async {
    final launches = <List<String>>[];
    final result = await withGitProcessStarter(
      () => runGitProcess(
        ['fetch'],
        workingDirectory: repo.path,
        network: true,
        environment: {
          ...ctrl.gitEnvironment,
          'GIT_SSH': 'synthetic-custom-launcher',
          'GIT_TERMINAL_PROMPT': '1',
        },
      ),
      (executable, args, {workingDirectory, environment}) async {
        expect(
          environment,
          containsPair('GIT_SSH', 'synthetic-custom-launcher'),
        );
        expect(environment, containsPair('GIT_TERMINAL_PROMPT', '0'));
        launches.add(args);
        return _FakeProcess();
      },
    );

    expect(result.ok, isTrue);
    expect(launches.single.skip(4), ['fetch']);
    expect(
      launches.single,
      isNot(contains('core.sshCommand=ssh -o BatchMode=yes')),
    );
  });

  testWidgets('timed out Git is killed and both output pipes are released', (
    tester,
  ) async {
    final process = _HangingProcess();
    addTearDown(process.output.close);
    addTearDown(process.errors.close);
    const timeout = Duration(seconds: 10);
    final started = Completer<void>();
    final running = withGitProcessStarter(
      () => runGitProcess(
        ['status'],
        workingDirectory: repo.path,
        timeout: timeout,
        environment: ctrl.gitEnvironment,
      ),
      (executable, args, {workingDirectory, environment}) async {
        started.complete();
        return process;
      },
    );
    await started.future;
    await tester.pump();
    expect(process.output.hasListener, isTrue);
    expect(process.errors.hasListener, isTrue);

    await tester.pump(timeout);
    final result = await running;
    expect((result.exitCode, result.stderr), (-1, 'git timed out'));
    expect(process.killedWith, ProcessSignal.sigkill);
    expect(process.output.hasListener, isFalse);
    expect(process.errors.hasListener, isFalse);
  });

  test(
    'branch switching puts branch names after the option separator',
    () async {
      List<String>? command;
      final result = await withGitProcessStarter(
        () => ctrl.gitCheckoutBranch('--detach'),
        (executable, args, {workingDirectory, environment}) async {
          if (args.contains('rev-parse')) return _FakeProcess(out: repo.path);
          command = args;
          return _FakeProcess(code: 1, err: 'invalid branch');
        },
      );

      expect(command?.skip(4), [
        'switch',
        '--no-guess',
        '--',
        '--detach',
      ], reason: result.output);
    },
  );

  test('saving while Git changes the working tree reports the block', () async {
    final file = File(p.join(repo.path, 'a.txt'));
    await file.writeAsString('on disk');
    await ctrl.openFile(file.path);
    ctrl.updateOpenedFileContent('new draft');

    final started = Completer<void>();
    final finish = Completer<({bool ok, String output})>();
    ctrl.debugGitRootRunner = (_) async => ProcessResult(1, 0, repo.path, '');
    ctrl.debugGitRunner = (_, _) {
      started.complete();
      return finish.future;
    };
    final switching = ctrl.gitCheckoutBranch('other');
    try {
      await started.future;
      await ctrl.saveOpenedFile();
      expect(
        ctrl.lastError,
        'Git operation in progress, try again when it finishes.',
      );
      expect(backend.rpcMethods, isNot(contains('WriteFile')));
      expect(ctrl.openedFileDirty, isTrue);
    } finally {
      finish.complete((ok: false, output: 'synthetic git failure'));
      await switching;
    }
  });

  testWidgets('opening the branch menu reloads the branch list', (
    tester,
  ) async {
    ctrl.testVcsState = VcsState(
      repoPath: repo.uri.toString(),
      currentRef: 'main',
    );
    ctrl.testBranches = [(name: 'deleted-branch', isCurrent: false)];
    InspectorGitActions? actions;
    await withGitProcessStarter(
      () async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: StatefulBuilder(
                builder: (context, setState) {
                  final state = actions ??= InspectorGitActions(
                    readController: () => ctrl,
                    isMounted: () => context.mounted,
                    updatePanel: setState,
                  )..syncScope(ctrl);
                  return InspectorGitTab(ctrl, state);
                },
              ),
            ),
          ),
        );
        addTearDown(() => actions?.dispose());
        await tester.pumpAndSettle();
        expect(actions!.gitBranches.single.name, 'deleted-branch');

        ctrl.testBranches = [(name: 'new-branch', isCurrent: false)];
        await tester.tap(find.text('main'));
        await tester.pumpAndSettle();

        expect(find.text('new-branch'), findsOneWidget);
        expect(find.text('deleted-branch'), findsNothing);
        await tester.pumpWidget(const SizedBox.shrink());
      },
      (executable, args, {workingDirectory, environment}) async {
        expect(args.skip(4), ['worktree', 'list', '--porcelain']);
        return _FakeProcess();
      },
    );
  });

  test('commit reply with error body is reported as failure', () async {
    backend.commitReply = {'error': 'nothing to commit'};
    final result = await ctrl.gitCommit('test commit');
    expect(backend.rpcMethods, contains('GitCommit'));
    expect((result, ctrl.lastError), (false, 'nothing to commit'));
  });
}
