import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/agy_controller.dart';
import 'package:agy_client/core/git_discard.dart';
import 'package:agy_client/core/models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

const _settings = ClientSettings(
  autoStartServer: false,
  accounts: [
    AccountProfile(
      id: 'b',
      appDataDir: 'antigravity',
      isolated: true,
      email: 'b@example.invalid',
    ),
    AccountProfile(
      id: 'c',
      appDataDir: 'antigravity',
      isolated: true,
      email: 'c@example.invalid',
    ),
  ],
);

const _attachment = PendingAttachment(
  name: 'same-name.png',
  mimeType: 'image/png',
  base64Data: 'AQ==',
);

class _Backend extends FakeNativeBackend {
  _Backend({ClientSettings settings = _settings, String state = 'running'})
    : super(
        nativeLoaded: false,
        initialSettings: settings,
        serverState: state,
        supportsEventWakeup: true,
      );

  String primary = 'default';
  int sends = 0;
  List<Map<String, dynamic>> history = [];
  Completer<List<CoreEvent>>? holdPoll;
  bool failStart = false;

  @override
  void startServerAsync({
    String? binaryPath,
    String? appDataDir,
    String? profileId,
    bool isolated = false,
  }) {
    if (failStart) throw StateError('Could not start the server');
    super.startServerAsync(
      binaryPath: binaryPath,
      appDataDir: appDataDir,
      profileId: profileId,
      isolated: isolated,
    );
    primary = profileId!;
  }

  @override
  Future<List<CoreEvent>> pollEventsAsync() {
    final events = pollEvents();
    final held = holdPoll;
    holdPoll = null;
    return held?.future ?? Future.value(events);
  }

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    final isSend = method == 'SendUserCascadeMessage';
    if (isSend) sends++;
    enqueueEvent(
      CoreEvent(
        type: 'rpcResult',
        raw: {
          'requestId': requestId,
          'ok': !isSend,
          if (isSend) 'error': 'Send timed out',
          'data': switch (method) {
            'GetCascadeTrajectorySteps' => {'steps': history},
            'Probe' => {'profile': primary},
            _ => <String, dynamic>{},
          },
        },
      ),
    );
  }
}

Future<void> _settle(WidgetTester tester, Future<void> future) async {
  var done = false;
  future.whenComplete(() => done = true);
  for (var i = 0; i < 50 && !done; i++) {
    await tester.pump(const Duration(milliseconds: 20));
  }
  expect(done, isTrue, reason: 'Future did not complete after pumping');
  await future;
}

class _Controller extends HermeticTestController {
  _Controller(_Backend backend) : super(backend: backend);

  @override
  Future<void> refreshWslDistros() async {}
}

class _RacingReviewFile extends Fake implements File {
  _RacingReviewFile(this.target, this.beforeMove, this.afterMove);

  final File target;
  final void Function() beforeMove;
  final void Function() afterMove;

  @override
  String get path => target.path;

  @override
  RandomAccessFile openSync({FileMode mode = FileMode.read}) =>
      target.openSync(mode: mode);

  @override
  File renameSync(String newPath) {
    beforeMove();
    final moved = target.renameSync(newPath);
    afterMove();
    return moved;
  }
}

class _AsyncWorkspace extends Fake implements Directory {
  _AsyncWorkspace(this.directory);

  final Directory directory;

  @override
  String resolveSymbolicLinksSync() =>
      throw StateError('Workspace resolution ran on the calling isolate');

  @override
  Future<String> resolveSymbolicLinks() => directory.resolveSymbolicLinks();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final (atomicSave, occupied) in [
    (true, false),
    (true, true),
    (false, true),
  ]) {
    for (final deleting in [false, true]) {
      test(
        'Review preserves a concurrent save '
        '(before move: $atomicSave, after move: $occupied, deleting: $deleting)',
        () {
          final root = Directory.systemTemp.createTempSync('agy-review-race-');
          addTearDown(() => root.deleteSync(recursive: true));
          final target = File(p.join(root.path, 'file.txt'))
            ..writeAsStringSync('agent');
          final resolvedTargetPath = target.resolveSymbolicLinksSync();
          final pin = File(p.join(root.path, '.pin'));
          final external = File(p.join(root.path, '.save'))
            ..writeAsStringSync('external');
          final staged = deleting
              ? null
              : (File(p.join(root.path, '.stage'))
                  ..writeAsStringSync('restored'));
          linkFileExclusive(target, pin);
          final outside = Zone.current;
          final racing = _RacingReviewFile(
            target,
            () {
              if (atomicSave) external.renameSync(target.path);
            },
            () {
              if (occupied) target.writeAsStringSync('second save');
            },
          );
          final backup = File('${pin.path}.backup');

          expect(
            () => IOOverrides.runZoned(
              () => AgyController.commitReviewChangeSync(
                target.uri.toString(),
                [root.path],
                utf8.encode('agent'),
                (pin: pin, staged: staged),
              ),
              createFile: (path) =>
                  (p.equals(path, target.path) ||
                      p.equals(path, resolvedTargetPath))
                  ? racing
                  : outside.run(() => File(path)),
            ),
            throwsA(
              isA<StateError>().having(
                (e) => e.message,
                'conflict',
                allOf([
                  contains('Review revert conflict'),
                  if (occupied) contains(backup.path),
                ]),
              ),
            ),
          );
          expect(
            target.readAsStringSync(),
            occupied ? 'second save' : 'external',
          );
          expect(pin.readAsStringSync(), 'agent');
          expect(backup.existsSync(), occupied);
          if (occupied) {
            expect(
              backup.readAsStringSync(),
              atomicSave ? 'external' : 'agent',
            );
          }
        },
      );
    }
  }

  for (final failRestart in [false, true]) {
    testWidgets(
      'A → B → C rolls back to B when C fails (restart failure: $failRestart)',
      (tester) async {
        final backend = _Backend()..failStart = failRestart;
        final writes = <(String, String)>[];
        final saveB = Completer<ClientSettings>();
        final saveC = Completer<ClientSettings>();
        final controller = _Controller(backend)
          ..debugPersistClientSettings = (before, next) {
            writes.add((before.activeAccountId, next.activeAccountId));
            return next.activeAccountId == 'b' ? saveB.future : saveC.future;
          };
        addTearDown(controller.dispose);
        await controller.initialize();
        await tester.pump();

        final switchB = controller.switchAccount('b');
        final switchC = controller.switchAccount('c');
        saveB.complete(_settings.copyWith(activeAccountId: 'b'));
        await tester.pump();
        await switchB;
        expect(writes, [('default', 'b'), ('b', 'c')]);
        expect(backend.primary, 'default');
        await expectLater(controller.rpc('Probe'), throwsStateError);

        saveC.completeError(StateError('Could not save C'));
        await tester.pump();
        await switchC;
        expect(controller.settings.activeAccountId, 'b');
        expect(controller.activeAccount.id, 'b');
        if (failRestart) {
          expect(controller.serverStatus.state, 'stopped');
          expect(backend.stopServerAsyncCalls, 1);
          backend.failStart = false;
          controller.startServer();
        }
        await tester.pump();
        await pumpWidgetUntil(tester, () => controller.serverStatus.isRunning);
        final probe = controller.rpc('Probe');
        await _settle(tester, probe);
        expect((await probe)['profile'], 'b');
        expect(backend.startServerCalls, 1);
      },
    );
  }

  testWidgets(
    'a batch spanning a profile switch keeps surviving worker status',
    (tester) async {
      final backend = _Backend();
      final controller = _Controller(backend);
      addTearDown(controller.dispose);
      await controller.initialize();
      await tester.pump();

      final held = backend.holdPoll = Completer<List<CoreEvent>>();
      final events = [
        const CoreEvent(
          type: 'serverStatus',
          raw: {
            'status': {'state': 'error', 'lastError': 'old primary'},
          },
        ),
        for (final id in ['b', 'c', 'removed'])
          CoreEvent(
            type: 'poolWorkerStatus',
            raw: {
              'profileId': id,
              'status': {'state': 'running', 'pid': 987, 'port': 9876},
            },
          ),
      ];
      backend.enqueueEvents(events);
      await tester.pump();
      expect(backend.holdPoll, isNull);
      await controller.switchAccount('b');
      held.complete(events);
      await tester.pump();
      await tester.pump(Duration.zero);

      expect(controller.serverStatus.isRunning, isTrue);
      expect(controller.serverStatus.pid, 4242);
      expect(controller.poolWorkerStatuses.keys, ['c']);
      expect(controller.poolWorkerStatusFor('c').pid, 987);
    },
  );

  for (final (label, text, attachments, unrelated)
      in <(String, String, List<PendingAttachment>, Map<String, dynamic>)>[
        (
          'different attachment',
          'same',
          [_attachment],
          {
            'query': 'same',
            'media': [
              {..._attachment.toMediaJson(), 'inlineData': 'Ag=='},
            ],
          },
        ),
        ('arbitrary empty step', '', [_attachment], {'query': ''}),
        (
          'missing media identity',
          'same',
          [_attachment],
          {
            'query': 'same',
            'media': [
              {'description': _attachment.name},
            ],
          },
        ),
        (
          'text-only send',
          'same',
          [],
          {
            'query': 'same',
            'media': [_attachment.toMediaJson()],
          },
        ),
      ]) {
    testWidgets('timed-out send is not confirmed by $label', (tester) async {
      final backend = _Backend();
      final controller = _Controller(backend);
      addTearDown(controller.dispose);
      await controller.initialize();
      final selecting = controller.selectConversation('chat');
      await _settle(tester, selecting);

      backend.history = [
        {'userInput': unrelated},
      ];
      final sending = controller.sendMessage(text, attachments: attachments);
      await _settle(tester, sending);
      final queued = controller.queuedMessages.single;
      expect(queued.error, contains('timed out'));
      expect(backend.sends, 1);

      backend.history = [
        {
          'userInput': {
            'query': text,
            if (attachments.isNotEmpty) 'media': [_attachment.toMediaJson()],
          },
        },
      ];
      controller.retryQueuedMessage(queued);
      for (var i = 0; i < 40 && controller.queuedMessages.isNotEmpty; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(controller.queuedMessages, isEmpty);
      expect(backend.sends, 1);
      await tester.pump(Duration.zero);
    });
  }

  test(
    'Git discard prepares off-isolate and preserves path validation',
    () async {
      final root = Directory.systemTemp.createTempSync('agy-discard-prep-');
      addTearDown(() => root.deleteSync(recursive: true));
      final workspace = Directory(p.join(root.path, 'nested'))..createSync();
      final tracked = File(p.join(root.path, 'tracked.txt'))
        ..writeAsStringSync('indexed');
      Future<void> git(List<String> args) async {
        final result = await Process.run(
          'git',
          args,
          workingDirectory: root.path,
          environment: hermeticGitEnvironment,
        );
        expect(result.exitCode, 0, reason: result.stderr.toString());
      }

      await git(['init', '-q']);
      await git(['add', '--', 'tracked.txt']);
      await tracked.writeAsString('modified');
      final backend = _Backend(
        settings: _settings.copyWith(
          activeWorkspaceUri: workspace.uri.toString(),
        ),
        state: 'stopped',
      );
      final controller = _Controller(backend);
      addTearDown(controller.dispose);
      await controller.initialize();

      final outside = Zone.current;
      await IOOverrides.runZoned(
        () async {
          for (final path in ['../tracked.txt', '.GiT/config', tracked.path]) {
            final result = await controller.gitDiscardFile(path);
            expect(result.ok, isFalse);
            expect(result.output, contains('inside the active workspace'));
          }
          final directory = await controller.gitDiscardFile('nested');
          expect(directory.ok, isFalse);
          expect(directory.output, contains('Only regular files'));
          final discard = await controller.gitDiscardFile('tracked.txt');
          expect(discard.ok, isTrue, reason: discard.output);
          expect(await tracked.readAsString(), 'indexed');
        },
        createDirectory: (path) => p.equals(path, workspace.path)
            ? _AsyncWorkspace(workspace)
            : outside.run(() => Directory(path)),
      );
    },
  );
}
