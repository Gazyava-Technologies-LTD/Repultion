import 'dart:async';
import 'dart:io';

import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/controllers/workspace.dart';
import 'package:agy_client/core/git_discard.dart';
import 'package:agy_client/core/models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _Backend extends FakeNativeBackend {
  _Backend({String? activeWorkspaceUri})
    : super(
        nativeLoaded: false,
        serverState: 'running',
        supportsEventWakeup: true,
        initialSettings: ClientSettings(
          autoStartServer: false,
          activeWorkspaceUri: activeWorkspaceUri,
        ),
      );

  final startedVcsWatches = <String>[];
  final stoppedWatches = <String>[];

  String? get lastVcsWatch =>
      startedVcsWatches.isEmpty ? null : startedVcsWatches.last;

  @override
  void startStream(
    String id,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    if (method == 'WatchVersionControlState') {
      startedVcsWatches.add(id);
    }
  }

  @override
  void stopStream(String id) {
    stoppedWatches.add(id);
  }

  void publishVcs(Directory repo, {String ref = 'main', String path = 'doc.txt'}) {
    final streamId = lastVcsWatch;
    expect(streamId, isNotNull);
    enqueueEvent(
      CoreEvent(
        type: 'streamMessage',
        raw: {
          'streamId': streamId!,
          'payload': {
            'state': {
              'vcsType': 'git',
              'currentRef': ref,
              'repoPath': repo.path,
              'workingDirectoryChanges': [
                {'path': path, 'status': 'M'},
              ],
            },
          },
        },
      ),
    );
  }
}

class _Controller extends HermeticTestController {
  _Controller(this.fakeBackend) : super(backend: fakeBackend);

  final _Backend fakeBackend;
  List<Map<String, dynamic>> diffs = const [];

  WorkspaceController get testWorkspace => workspaceController;

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    switch (method) {
      case 'GetTrajectoryFileDiffs':
        return {'diffs': diffs};
      default:
        return const {};
    }
  }
}

Future<void> _waitUntil(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 10),
  String reason = 'condition did not become true',
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Timed out after $timeout: $reason');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

Future<void> _initRepo(Directory repo, Map<String, String> files) async {
  Future<void> git(List<String> args) async {
    final res = await Process.run(
      'git',
      args,
      workingDirectory: repo.path,
      environment: hermeticGitEnvironment,
    );
    expect(res.exitCode, 0, reason: res.stderr.toString());
  }

  await git(['init', '-q', '-b', 'main']);
  await git(['config', 'core.autocrlf', 'false']);
  for (final entry in files.entries) {
    File(p.join(repo.path, entry.key))
      ..createSync(recursive: true)
      ..writeAsStringSync(entry.value);
  }
  await git(['add', '.']);
  await git([
    '-c',
    'user.name=Test',
    '-c',
    'user.email=test@example.invalid',
    '-c',
    'commit.gpgsign=false',
    'commit',
    '-qm',
    'init',
  ]);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('revert works when the workspace root is a symlink', () async {
    final temp = Directory.systemTemp.createTempSync('agy-ws-symlink-');
    addTearDown(() => temp.deleteSync(recursive: true));

    final realRoot = Directory(p.join(temp.path, 'real'))..createSync();
    final outside = Directory(p.join(temp.path, 'outside'))..createSync();
    final linkRoot = Link(p.join(temp.path, 'ws-link'))
      ..createSync(realRoot.path);

    final doc = File(p.join(realRoot.path, 'doc.txt'))
      ..writeAsStringSync('agent');
    final secret = File(p.join(outside.path, 'secret.txt'))
      ..writeAsStringSync('agent');
    final innerLink = Link(p.join(realRoot.path, 'inner-link.txt'))
      ..createSync(secret.path);
    final innerDirLink = Link(p.join(realRoot.path, 'linked-dir'))
      ..createSync(outside.path);
    final nestedSecret = File(p.join(outside.path, 'nested.txt'))
      ..writeAsStringSync('agent');

    final backend = _Backend(activeWorkspaceUri: Uri.file(linkRoot.path).toString());
    final ctrl = _Controller(backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.openWorkspace(linkRoot.path);
    await ctrl.selectConversation('A');

    ctrl.diffs = [
      {
        'uri': Uri.file(p.join(linkRoot.path, 'doc.txt')).toString(),
        'originalContent': 'orig',
        'modifiedContent': 'agent',
      },
      {
        'uri': Uri.file(p.join(linkRoot.path, 'inner-link.txt')).toString(),
        'originalContent': 'orig',
        'modifiedContent': 'agent',
      },
      {
        'uri': Uri.file(
          p.join(linkRoot.path, 'linked-dir', 'nested.txt'),
        ).toString(),
        'originalContent': 'orig',
        'modifiedContent': 'agent',
      },
    ];
    await ctrl.refreshActiveDiffs();

    expect(
      await ctrl.revertFileDiff(ctrl.activeDiffs[0]),
      isTrue,
      reason: 'lastError=${ctrl.lastError}',
    );
    expect(doc.readAsStringSync(), 'orig');

    expect(await ctrl.revertFileDiff(ctrl.activeDiffs[1]), isFalse);
    expect(secret.readAsStringSync(), 'agent');
    expect(FileSystemEntity.isLinkSync(innerLink.path), isTrue);

    expect(await ctrl.revertFileDiff(ctrl.activeDiffs[2]), isFalse);
    expect(nestedSecret.readAsStringSync(), 'agent');
    expect(FileSystemEntity.isLinkSync(innerDirLink.path), isTrue);
  });

  test('reopening the same workspace keeps git busy and generation', () async {
    final temp = Directory.systemTemp.createTempSync('agy-ws-reopen-');
    addTearDown(() => temp.deleteSync(recursive: true));

    final repoA = Directory(p.join(temp.path, 'repo-a'))..createSync();
    final repoB = Directory(p.join(temp.path, 'repo-b'))..createSync();
    await _initRepo(repoA, {'a.txt': 'v1\n'});
    await _initRepo(repoB, {'b.txt': 'b1\n'});

    final fileA = File(p.join(repoA.path, 'a.txt'));
    final backend = _Backend();
    final ctrl = _Controller(backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.openWorkspace(repoA.path);
    await ctrl.openFile(fileA.path);

    final pullEntered = Completer<void>();
    final releasePull = Completer<({bool ok, String output})>();
    ctrl.debugGitRunner = (args, repo) {
      if (!pullEntered.isCompleted) pullEntered.complete();
      return releasePull.future;
    };

    final pullFuture = ctrl.gitPull();
    await pullEntered.future.timeout(const Duration(seconds: 10));

    final generationBefore = ctrl.workspaceGeneration;
    final watchesBefore = backend.startedVcsWatches.length;
    final stoppedBefore = backend.stoppedWatches.length;
    expect(ctrl.gitWorkingTreeBusy, isTrue);

    await ctrl.openWorkspace('${repoA.path}/');
    expect(ctrl.workspaceGeneration, generationBefore);
    expect(ctrl.gitWorkingTreeBusy, isTrue);
    expect(backend.startedVcsWatches.length, watchesBefore);
    expect(backend.stoppedWatches.length, stoppedBefore);

    await ctrl.openWorkspace(repoB.path);
    expect(ctrl.gitWorkingTreeBusy, isFalse);

    await ctrl.openWorkspace(repoA.path);
    expect(ctrl.gitWorkingTreeBusy, isTrue);
    await ctrl.openFile(fileA.path);
    expect(ctrl.openedFileContent, 'v1\n');

    fileA.writeAsStringSync('v2\n');
    releasePull.complete((ok: true, output: 'updated'));
    await pullFuture;

    expect(ctrl.gitWorkingTreeBusy, isFalse);
    expect(ctrl.openedFileContent, 'v2\n');
  });

  test('equal vcs snapshot from a new event keeps discard valid', () async {
    final temp = Directory.systemTemp.createTempSync('agy-ws-vcs-eq-');
    addTearDown(() => temp.deleteSync(recursive: true));
    final repo = Directory(p.join(temp.path, 'repo'))..createSync();
    await _initRepo(repo, {'doc.txt': 'base\n'});
    final doc = File(p.join(repo.path, 'doc.txt'))..writeAsStringSync('dirty\n');

    final backend = _Backend();
    final ctrl = _Controller(backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.openWorkspace(repo.path);
    await _waitUntil(
      () => backend.lastVcsWatch != null,
      reason: 'VCS watch did not start',
    );

    backend.publishVcs(repo, ref: 'main', path: 'doc.txt');
    await _waitUntil(
      () => ctrl.vcsState.currentRef == 'main',
      reason: 'first VCS event was not delivered',
    );
    final first = ctrl.vcsState;

    backend.publishVcs(repo, ref: 'main', path: 'doc.txt');
    await _waitUntil(
      () => !identical(ctrl.vcsState, first),
      reason: 'second VCS event did not replace snapshot instance',
    );

    expect(ctrl.isCurrentVcsSnapshot(first), isTrue);
    final result = await ctrl.gitDiscardFile('doc.txt', snapshot: first);
    expect(result.ok, isTrue, reason: result.output);
    expect(doc.readAsStringSync(), 'base\n');

    backend.publishVcs(repo, ref: 'other', path: 'doc.txt');
    await _waitUntil(
      () => ctrl.vcsState.currentRef == 'other',
      reason: 'changed VCS event was not delivered',
    );
    expect(ctrl.isCurrentVcsSnapshot(first), isFalse);
  });

  test('leftover .agy-review files are swept at startup', () async {
    final temp = Directory.systemTemp.createTempSync('agy-ws-sweep-');
    addTearDown(() => temp.deleteSync(recursive: true));
    final root = Directory(p.join(temp.path, 'ws'))..createSync();
    final outside = Directory(p.join(temp.path, 'outside'))..createSync();
    final sub = Directory(p.join(root.path, 'sub'))..createSync();
    final nodeModules = Directory(p.join(root.path, 'node_modules'))
      ..createSync();
    final staleTime = DateTime.now().subtract(
      leftoverReviewFileMinAge + const Duration(minutes: 5),
    );

    final leftoverOriginal = File(
      p.join(root.path, '.agy-review-999999-a1b2c3d4.original'),
    )
      ..writeAsStringSync('orig')
      ..setLastModifiedSync(staleTime);
    final leftoverTmp = File(
      p.join(sub.path, '.agy-review-999999-deadbeef.tmp'),
    )
      ..writeAsStringSync('tmp')
      ..setLastModifiedSync(staleTime);
    final ownPidOld = File(
      p.join(root.path, '.agy-review-$pid-abcd1234.tmp'),
    )
      ..writeAsStringSync('own-pid')
      ..setLastModifiedSync(staleTime);
    final freshForeign = File(
      p.join(root.path, '.agy-review-999999-fedcba98.tmp'),
    )..writeAsStringSync('fresh');
    final livePidOld = File(
      p.join(root.path, '.agy-review-1-12345678.original'),
    )
      ..writeAsStringSync('live-pid')
      ..setLastModifiedSync(staleTime);
    final nodeModulesOld = File(
      p.join(nodeModules.path, '.agy-review-999999-99999999.tmp'),
    )
      ..writeAsStringSync('ignored-dir')
      ..setLastModifiedSync(staleTime);
    final backupFile = File(
      p.join(root.path, '.agy-review-999999-a1b2c3d4.original.backup'),
    )
      ..writeAsStringSync('keep-backup')
      ..setLastModifiedSync(staleTime);
    final secret = File(p.join(outside.path, 'secret.txt'))
      ..writeAsStringSync('secret');
    final symlinkTmp = Link(
      p.join(root.path, '.agy-review-999999-11111111.tmp'),
    )..createSync(secret.path);
    final outsideTmp = File(
      p.join(outside.path, '.agy-review-999999-22222222.tmp'),
    )
      ..writeAsStringSync('outside-tmp')
      ..setLastModifiedSync(staleTime);
    Link(p.join(root.path, 'linked-dir')).createSync(outside.path);

    final backend = _Backend(activeWorkspaceUri: root.uri.toString());
    final ctrl = _Controller(backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();

    await _waitUntil(
      () => !leftoverOriginal.existsSync() && !leftoverTmp.existsSync(),
      reason: 'stale leftover .agy-review files were not removed at startup',
    );
    expect(ownPidOld.existsSync(), isTrue);
    expect(freshForeign.existsSync(), isTrue);
    if (Platform.isLinux && Directory('/proc/1').existsSync()) {
      expect(livePidOld.existsSync(), isTrue);
    }
    expect(nodeModulesOld.existsSync(), isTrue);
    expect(backupFile.existsSync(), isTrue);
    expect(FileSystemEntity.isLinkSync(symlinkTmp.path), isTrue);
    expect(secret.readAsStringSync(), 'secret');
    expect(outsideTmp.existsSync(), isTrue);
  });

  test('discard falls back to copy and verify when hard links fail', () async {
    final temp = Directory.systemTemp.createTempSync('agy-ws-exdev-');
    addTearDown(() => temp.deleteSync(recursive: true));
    final repo = Directory(p.join(temp.path, 'repo'))..createSync();
    await _initRepo(repo, {'doc.txt': 'original\n'});
    final doc = File(p.join(repo.path, 'doc.txt'))
      ..writeAsStringSync('dirty\n');

    final backend = _Backend();
    final ctrl = _Controller(backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.openWorkspace(repo.path);

    var linkCalls = 0;
    addTearDown(() => debugLinkFileExclusive = null);
    debugLinkFileExclusive = (_, destination) {
      linkCalls++;
      throw FileSystemException(
        'Invalid cross-device link',
        destination.path,
        OSError('EXDEV', Platform.isWindows ? 17 : 18),
      );
    };

    final discardResult = await ctrl.gitDiscardFile('doc.txt');
    expect(discardResult.ok, isTrue, reason: discardResult.output);
    expect(doc.readAsStringSync(), 'original\n');
    expect(linkCalls, greaterThanOrEqualTo(2));

    doc.writeAsStringSync('agent\n');
    final reviewCallsBefore = linkCalls;
    await ctrl.selectConversation('A');
    ctrl.diffs = [
      {
        'uri': doc.uri.toString(),
        'originalContent': 'original\n',
        'modifiedContent': 'agent\n',
      },
    ];
    await ctrl.refreshActiveDiffs();
    expect(
      await ctrl.revertFileDiff(ctrl.activeDiffs.single),
      isTrue,
      reason: 'lastError=${ctrl.lastError}',
    );
    expect(doc.readAsStringSync(), 'original\n');
    expect(linkCalls, greaterThan(reviewCallsBefore));

    // EEXIST must never fall back to copying over an existing file.
    final dst = File(p.join(temp.path, 'existing.txt'))
      ..writeAsStringSync('keep');
    debugLinkFileExclusive = (_, destination) {
      throw FileSystemException(
        'File exists',
        destination.path,
        OSError('EEXIST', Platform.isWindows ? 80 : 17),
      );
    };
    expect(
      () => publishFileExclusiveSync(doc, dst),
      throwsA(isA<FileSystemException>()),
    );
    expect(
      () => pinFileExclusiveSync(doc, dst),
      throwsA(isA<FileSystemException>()),
    );
    expect(dst.readAsStringSync(), 'keep');

    // Verify platform-specific unsupported hard-link error codes.
    final unsupportedCodes = Platform.isWindows
        ? [1, 5, 17, 50]
        : (Platform.isMacOS || Platform.isIOS)
        ? [1, 18, 45, 102]
        : [1, 18, 95];
    for (final code in unsupportedCodes) {
      expect(
        isHardLinkUnsupportedError(
          FileSystemException('err', dst.path, OSError('err', code)),
        ),
        isTrue,
        reason: 'expected code $code to trigger fallback',
      );
    }
    expect(
      isHardLinkUnsupportedError(
        FileSystemException(
          'exists',
          dst.path,
          OSError('EEXIST', Platform.isWindows ? 80 : 17),
        ),
      ),
      isFalse,
    );
  });

  test('chmod failure during copy fallback and review revert is best-effort', () async {
    if (Platform.isWindows) return;
    final temp = Directory.systemTemp.createTempSync('agy-ws-chmod-');
    addTearDown(() => temp.deleteSync(recursive: true));
    final repo = Directory(p.join(temp.path, 'repo'))..createSync();
    final source = File(p.join(repo.path, 'script.sh'))
      ..writeAsStringSync('#!/bin/sh\necho ok\n');
    final chmodSrc = Process.runSync('chmod', ['755', '--', source.path]);
    expect(chmodSrc.exitCode, 0);

    var chmodCalls = 0;
    addTearDown(() {
      debugLinkFileExclusive = null;
      debugChmodRunner = null;
    });
    debugLinkFileExclusive = (_, destination) {
      throw FileSystemException(
        'Invalid cross-device link',
        destination.path,
        const OSError('EXDEV', 18),
      );
    };
    debugChmodRunner = (mode, path) {
      chmodCalls++;
      return ProcessResult(0, 1, '', 'EPERM');
    };

    final copied = File(p.join(temp.path, 'copied.sh'));
    publishFileExclusiveSync(source, copied, preserveMode: true);
    expect(copied.existsSync(), isTrue);
    expect(copied.readAsStringSync(), '#!/bin/sh\necho ok\n');
    expect(chmodCalls, greaterThanOrEqualTo(1));

    final pin = File(p.join(temp.path, 'pin.sh'));
    final callsBeforePin = chmodCalls;
    expect(pinFileExclusiveSync(source, pin), isFalse);
    expect(pin.existsSync(), isTrue);
    expect(chmodCalls, callsBeforePin);

    // Review revert must succeed even when chmod fails on staged file.
    final backend = _Backend();
    final ctrl = _Controller(backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.openWorkspace(repo.path);
    await ctrl.selectConversation('A');
    ctrl.diffs = [
      {
        'uri': source.uri.toString(),
        'originalContent': '#!/bin/sh\necho orig\n',
        'modifiedContent': '#!/bin/sh\necho ok\n',
      },
    ];
    await ctrl.refreshActiveDiffs();
    expect(
      await ctrl.revertFileDiff(ctrl.activeDiffs.single),
      isTrue,
      reason: 'lastError=${ctrl.lastError}',
    );
    expect(source.readAsStringSync(), '#!/bin/sh\necho orig\n');
  });

  test('isGitWorkingTreeBusyFor handles symmetric unresolved op and symlink aliases', () async {
    final temp = Directory.systemTemp.createTempSync('agy-ws-busy-sym-');
    addTearDown(() => temp.deleteSync(recursive: true));
    final realRepo = Directory(p.join(temp.path, 'real-repo'))..createSync();
    await _initRepo(realRepo, {'a.txt': 'v1\n'});
    final sub = Directory(p.join(realRepo.path, 'sub'))..createSync();
    final linkRepo = Link(p.join(temp.path, 'link-repo'))
      ..createSync(realRepo.path);

    final backend = _Backend();
    final ctrl = _Controller(backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.openWorkspace(realRepo.path);
    await _waitUntil(
      () => ctrl.testWorkspace.resolvedWorkspaceKeys.containsKey(
        WorkspaceController.fileKey(realRepo.path),
      ),
      reason: 'resolvedWorkspaceKeys did not cache realRepo path',
    );

    // Symmetric check: active op started in /repo/sub with repoKey == null
    // while active workspace knows repoKey == /repo.
    final realKey = WorkspaceController.fileKey(
      realRepo.resolveSymbolicLinksSync(),
    );
    final subKey = WorkspaceController.fileKey(sub.resolveSymbolicLinksSync());
    ctrl.testWorkspace.gitRoots[realKey] = realKey;
    ctrl.testWorkspace.activeWorkingTreeOps[1] = (
      workspaceKey: subKey,
      repoKey: null,
    );
    expect(ctrl.testWorkspace.isGitWorkingTreeBusyFor(realRepo.path), isTrue);

    // Symlink alias check after openWorkspace caches resolvedWorkspaceKeys.
    ctrl.testWorkspace.activeWorkingTreeOps.clear();
    await ctrl.openWorkspace(linkRepo.path);
    await _waitUntil(
      () => ctrl.testWorkspace.resolvedWorkspaceKeys.containsKey(
        WorkspaceController.fileKey(linkRepo.path),
      ),
      reason: 'resolvedWorkspaceKeys did not cache symlink alias',
    );
    ctrl.testWorkspace.activeWorkingTreeOps[2] = (
      workspaceKey: realKey,
      repoKey: realKey,
    );
    expect(ctrl.testWorkspace.isGitWorkingTreeBusyFor(linkRepo.path), isTrue);
    expect(ctrl.gitWorkingTreeBusy, isTrue);
    ctrl.testWorkspace.activeWorkingTreeOps.clear();
    expect(ctrl.gitWorkingTreeBusy, isFalse);
  });

  test('reopening symlinked workspace keeps git busy immediately before resolveSymbolicLinks completes', () async {
    final temp = Directory.systemTemp.createTempSync('agy-ws-link-reopen-');
    addTearDown(() => temp.deleteSync(recursive: true));

    final realRepo = Directory(p.join(temp.path, 'real-repo'))..createSync();
    final repoB = Directory(p.join(temp.path, 'repo-b'))..createSync();
    await _initRepo(realRepo, {'a.txt': 'v1\n'});
    await _initRepo(repoB, {'b.txt': 'b1\n'});
    final linkRepo = Link(p.join(temp.path, 'link-repo'))
      ..createSync(realRepo.path);

    final backend = _Backend();
    final ctrl = _Controller(backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.openWorkspace(linkRepo.path);

    final pullEntered = Completer<void>();
    final releasePull = Completer<({bool ok, String output})>();
    ctrl.debugGitRunner = (args, repo) {
      if (!pullEntered.isCompleted) pullEntered.complete();
      return releasePull.future;
    };

    final pullFuture = ctrl.gitPull();
    await pullEntered.future.timeout(const Duration(seconds: 10));
    expect(ctrl.gitWorkingTreeBusy, isTrue);

    await ctrl.openWorkspace(repoB.path);
    expect(ctrl.gitWorkingTreeBusy, isFalse);

    await ctrl.openWorkspace(linkRepo.path);
    expect(ctrl.gitWorkingTreeBusy, isTrue);

    releasePull.complete((ok: true, output: 'updated'));
    await pullFuture;

    expect(ctrl.gitWorkingTreeBusy, isFalse);
    expect(ctrl.testWorkspace.activeWorkingTreeAliases, isEmpty);
  });
}
