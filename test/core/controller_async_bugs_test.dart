import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _Backend extends FakeNativeBackend {
  _Backend({super.nativeLoaded})
    : super(initialSettings: const ClientSettings(autoStartServer: false));

  int settingsReads = 0;
  int shutdownCalls = 0;

  @override
  ClientSettings getClientSettings() {
    settingsReads++;
    return super.getClientSettings();
  }

  @override
  void shutdown() => shutdownCalls++;
}

class _Controller extends HermeticTestController {
  _Controller(_Backend backend, {super.watchSettings})
    : super(
        backend: backend,
        geminiConfigFile: File('gemini-test/config.json'),
      );

  int geminiReads = 0;

  @override
  Future<void> loadGeminiUserSettings() async => geminiReads++;

  @override
  Future<void> refreshWslDistros() async {}
}

String _payload(String line) => jsonEncode({
  'ok': true,
  'data': [
    {'type': 'logLine', 'line': line},
  ],
});

Future<List<CoreEvent>> _decode(String raw) =>
    AgyCoreFfi.decodePollEventsAsync(raw, byteLength: utf8.encode(raw).length);

class _BatchedBackend extends _Backend {
  _BatchedBackend(this.first, this.last) : super(nativeLoaded: false);

  final List<CoreEvent> first;
  final List<CoreEvent> last;
  final largeBatch = Completer<List<CoreEvent>>();
  final startedChats = <String>[];
  int polls = 0;

  @override
  void startStream(
    String streamId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    if (streamId == 'agent_state') {
      startedChats.add(body['conversationId'] as String);
    }
  }

  @override
  Future<List<CoreEvent>> pollEventsAsync() async => switch (++polls) {
    1 => [...first, ...pollEvents()],
    2 => await largeBatch.future,
    3 => [...last, ...pollEvents()],
    _ => pollEvents(),
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'stop uses the nonblocking export and disposal still shuts down',
    () async {
      final backend = _Backend();
      final controller = _Controller(backend);
      addTearDown(controller.dispose);
      await controller.initialize();

      controller.stopServer();
      expect(backend.stopServerAsyncCalls, 1);
      expect(backend.stopServerCalls, 0);
      expect(backend.getServerStatus().state, 'stopped');
      expect(backend.shutdownCalls, 0);

      controller.dispose();
      expect(backend.shutdownCalls, 1);
    },
  );

  testWidgets('settings watcher debounces each target and releases timers', (
    tester,
  ) async {
    final backend = _Backend();
    const workspace = 'file:///local';
    backend.saveClientSettings(
      backend.getClientSettings().copyWith(activeWorkspaceUri: workspace),
    );
    final initialReads = backend.settingsReads;
    final controller = _Controller(backend, watchSettings: true);
    addTearDown(controller.dispose);
    final watchers = <String, StreamController<FileSystemEvent>>{};
    controller.debugSettingsWatcher = (directory) {
      final stream = StreamController<FileSystemEvent>();
      watchers[directory.path] = stream;
      return stream.stream;
    };
    final clientFile = File(p.absolute('client-test', 'client_settings.json'));
    final geminiFile = File(p.absolute('gemini-test', 'config.json'));
    await controller.initialize(dataDir: clientFile.parent.path);
    final client = watchers[clientFile.parent.path]!;
    final gemini = watchers[geminiFile.parent.path]!;
    expect(controller.geminiReads, 1);

    backend.saveClientSettings(
      controller.settings.copyWith(
        themeMode: 'dark',
        activeWorkspaceUri: 'file:///other',
      ),
    );
    client.add(FileSystemModifyEvent(clientFile.path, false, true));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));
    client.add(
      FileSystemMoveEvent('${clientFile.path}.tmp', false, clientFile.path),
    );
    gemini.add(FileSystemModifyEvent('${geminiFile.path}.lock', false, true));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 249));
    expect(backend.settingsReads, initialReads);
    expect(controller.geminiReads, 1);

    await tester.pump(const Duration(milliseconds: 1));
    expect(backend.settingsReads, initialReads + 1);
    expect(controller.settings.themeMode, 'dark');
    expect(controller.settings.activeWorkspaceUri, workspace);
    expect(controller.geminiReads, 1);

    gemini.add(FileSystemModifyEvent(geminiFile.path, false, true));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(backend.settingsReads, initialReads + 1);
    expect(controller.geminiReads, 2);

    client.add(FileSystemModifyEvent(clientFile.path, false, true));
    await tester.pump();
    controller.dispose();
    await tester.pump(const Duration(seconds: 5));
    expect(backend.settingsReads, initialReads + 1);
    expect(client.hasListener, isFalse);
    expect(gemini.hasListener, isFalse);
    unawaited(client.close());
    unawaited(gemini.close());
    await tester.pump();
  });

  for (final streamError in [false, true]) {
    testWidgets(
      'settings fall back to 5s polling (stream error: $streamError)',
      (tester) async {
        final backend = _Backend();
        final controller = _Controller(backend, watchSettings: true);
        addTearDown(controller.dispose);
        final client = StreamController<FileSystemEvent>();
        final gemini = StreamController<FileSystemEvent>();
        final clientDir = p.absolute('client-test');
        controller.debugSettingsWatcher = (directory) {
          if (directory.path != clientDir) return gemini.stream;
          if (!streamError) throw UnsupportedError('watch');
          return client.stream;
        };
        await controller.initialize(dataDir: clientDir);
        if (streamError) client.addError(StateError('watch failed'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 4999));
        expect(backend.settingsReads, 0);
        await tester.pump(const Duration(milliseconds: 1));
        expect(backend.settingsReads, 1);
        expect(controller.geminiReads, 1);

        controller.dispose();
        await tester.pump(const Duration(seconds: 5));
        expect(backend.settingsReads, 1);
        // The client stream is never listened to when watch creation throws.
        if (streamError) unawaited(client.close());
        unawaited(gemini.close());
        await tester.pump();
      },
    );
  }

  test(
    'queued Gemini edits merge independent changes from the same settings',
    () async {
      final directory = Directory.systemTemp.createTempSync(
        'agy-gemini-writes-',
      );
      addTearDown(() => directory.deleteSync(recursive: true));
      final file = File(p.join(directory.path, 'config.json'));
      final controller = createHermeticController(
        backend: _Backend(nativeLoaded: false),
        geminiConfigFile: file,
      );
      addTearDown(controller.dispose);
      final settings = controller.geminiUserSettings;
      await Future.wait([
        controller.updateGeminiUserSettings(
          settings.copyWith(useAiCredits: true),
        ),
        controller.updateGeminiUserSettings(
          settings.copyWith(enableTerminalSandbox: true),
        ),
      ]);

      expect(jsonDecode(file.readAsStringSync()), {
        'userSettings': {'useAiCredits': true, 'enableTerminalSandbox': true},
      });
    },
  );

  test(
    'Git root is cached and an old lookup cannot survive a workspace reset',
    () async {
      final controller = _Controller(_Backend(nativeLoaded: false));
      addTearDown(controller.dispose);
      final workspace = Directory.current.path;
      final roots = <Completer<ProcessResult>>[];
      var gitCalls = 0;
      controller.debugGitRootRunner = (path) {
        expect(path, workspace);
        final root = Completer<ProcessResult>();
        roots.add(root);
        return root.future;
      };
      controller.debugGitRunner = (args, repo) async {
        gitCalls++;
        return (ok: true, output: '');
      };
      await controller.initialize();
      await controller.openWorkspace(workspace);
      final otherWorkspace = Directory.systemTemp.createTempSync(
        'agy-git-root-other-',
      );
      addTearDown(() => otherWorkspace.deleteSync(recursive: true));
      final resolved = ProcessResult(0, 0, '$workspace\n', '');
      final first = controller.gitPull();
      expect(roots, hasLength(1));
      expect(gitCalls, 0);
      roots.last.complete(resolved);
      expect((await first).ok, isTrue);
      expect((await controller.gitPull()).ok, isTrue);
      expect(roots, hasLength(1));

      // Reopening the same workspace preserves the cached root (WS-9).
      await controller.openWorkspace(workspace);
      expect((await controller.gitPull()).ok, isTrue);
      expect(roots, hasLength(1));
      expect(gitCalls, 3);

      // Switching to a different workspace and back resets gitRoots.
      await controller.openWorkspace(otherWorkspace.path);
      await controller.openWorkspace(workspace);
      final stale = controller.gitPull();
      expect(roots, hasLength(2));
      await controller.openWorkspace(otherWorkspace.path);
      roots.last.complete(resolved);
      expect((await stale).ok, isFalse);
      expect(gitCalls, 3);
      await controller.openWorkspace(workspace);
      final current = controller.gitPull();
      expect(roots, hasLength(3));
      roots.last.complete(resolved);
      expect((await current).ok, isTrue);
      expect(gitCalls, 4);
    },
  );

  test(
    'discard refuses a workspace link retargeted during confirmation',
    () async {
      final root = Directory.systemTemp.createTempSync('agy-discard-link-');
      addTearDown(() => root.deleteSync(recursive: true));
      final repoA = Directory(p.join(root.path, 'repo-A'))..createSync();
      final repoB = Directory(p.join(root.path, 'repo-B'))..createSync();
      for (final repo in [repoA, repoB]) {
        final result = Process.runSync(
          'git',
          ['init', '-q'],
          workingDirectory: repo.path,
          environment: hermeticGitEnvironment,
        );
        expect(result.exitCode, 0, reason: result.stderr.toString());
      }
      final noteA = File(p.join(repoA.path, 'note.txt'))
        ..writeAsStringSync('A');
      final noteB = File(p.join(repoB.path, 'note.txt'))
        ..writeAsStringSync('B');
      final workspace = Link(p.join(root.path, 'current'))
        ..createSync(repoA.path);
      final controller = _Controller(_Backend(nativeLoaded: false));
      addTearDown(controller.dispose);
      await controller.initialize();
      await controller.openWorkspace(workspace.path);

      var confirmed = false;
      final discard = await controller.gitDiscardFile(
        'note.txt',
        confirmDelete: () async {
          workspace.updateSync(repoB.path);
          confirmed = true;
          return true;
        },
      );
      expect(confirmed, isTrue);
      expect(discard, (
        ok: false,
        output: 'Bad state: Workspace or editor changed',
      ));
      expect(noteA.readAsStringSync(), 'A');
      expect(noteB.readAsStringSync(), 'B');

      final gitRoots = <String>[];
      controller.debugGitRunner = (args, repo) async {
        gitRoots.add(repo);
        return (ok: true, output: '');
      };
      expect((await controller.gitPull()).ok, isTrue);
      expect((await controller.gitCheckoutBranch('branch')).ok, isTrue);
      expect(gitRoots, List.filled(2, repoB.resolveSymbolicLinksSync()));
    },
  );

  testWidgets(
    'drops messages and closes from an in-flight previous chat poll',
    (tester) async {
      final backend = _BatchedBackend([], [])..serverState = 'running';
      final controller = _Controller(backend);
      try {
        await controller.initialize();
        final firstChat = controller.selectConversation('chat-A');
        await tester.pump(const Duration(milliseconds: 200));
        await firstChat;
        await tester.pump(const Duration(milliseconds: 200));
        expect(backend.polls, 2);

        final nextChat = controller.selectConversation('chat-B');
        expect(backend.startedChats, ['chat-A', 'chat-B']);
        backend.largeBatch.complete([
          CoreEvent(
            type: 'streamMessage',
            raw: const {
              'streamId': 'agent_state',
              'payload': {
                'update': {
                  'mainTrajectoryUpdate': {
                    'stepsUpdate': {
                      'indices': [0],
                      'steps': [
                        {
                          'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
                          'plannerResponse': {'response': 'stale reply'},
                        },
                      ],
                    },
                  },
                },
              },
            },
          ),
          CoreEvent(
            type: 'streamClosed',
            raw: const {'streamId': 'agent_state'},
          ),
        ]);
        await tester.pump();
        final receivedSteps = controller.activeSteps
            .map((step) => step.text)
            .toList();
        await tester.pump(const Duration(milliseconds: 200));
        await nextChat;
        await tester.pump(const Duration(milliseconds: 1500));
        expect(
          [receivedSteps, backend.startedChats],
          [[], ['chat-A', 'chat-B']],
        );
      } finally {
        controller.dispose();
      }
    },
  );

  test('poll decoder dispatches above 512 KiB of UTF-8 bytes', () async {
    const threshold = 512 * 1024;
    final line = 'x' * (threshold - _payload('').length);
    final atLimit = _payload(line);
    final large = _payload('${line.substring(1)}é');
    expect(utf8.encode(atLimit), hasLength(threshold));
    expect(utf8.encode(large), hasLength(threshold + 1));
    var inlineDone = false;
    var isolateDone = false;
    final inline = _decode(atLimit).then((events) {
      inlineDone = true;
      return events;
    });
    final isolated = _decode(large).then((events) {
      isolateDone = true;
      return events;
    });
    await Future<void>.value();
    expect(inlineDone, isTrue);
    expect(isolateDone, isFalse);
    expect((await inline).single.raw['line'], line);
    expect((await isolated).single.raw['line'], '${line.substring(1)}é');
  });

  testWidgets(
    'small, large and small batches apply in FIFO order without overlap',
    (tester) async {
      final largeLine = 'x' * (512 * 1024);
      final largeBatch = (await tester.runAsync(
        () => _decode(_payload(largeLine)),
      ))!;
      final backend = _BatchedBackend(
        await _decode(_payload('first')),
        await _decode(_payload('third')),
      );
      final controller = _Controller(backend);
      addTearDown(controller.dispose);
      await controller.initialize();

      await tester.pump(const Duration(milliseconds: 200));
      expect(controller.logs.last, 'first');
      await tester.pump(const Duration(milliseconds: 200));
      expect(backend.polls, 2);
      controller.setInTray(true);
      controller.setInTray(false);
      await tester.pump(const Duration(seconds: 1));
      expect(backend.polls, 2);
      expect(controller.logs.last, 'first');

      backend.largeBatch.complete(largeBatch);
      await tester.pump();
      expect(controller.logs.last, largeLine);
      await tester.pump(const Duration(milliseconds: 200));
      expect(controller.logs.skip(controller.logs.length - 3), [
        'first',
        largeLine,
        'third',
      ]);
      controller.dispose();
    },
  );
}
