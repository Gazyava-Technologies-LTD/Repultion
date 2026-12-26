import 'dart:async';
import 'dart:io';

import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/update_checker.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _VersionBackend extends FakeNativeBackend {
  _VersionBackend(this.initialPath) : super(serverState: 'running');

  final String initialPath;

  @override
  ServerStatus getServerStatus() => ServerStatus(
    state: 'running',
    port: 7671,
    binaryPath: lastStartedBinaryPath ?? initialPath,
  );
}

class _Controller extends HermeticTestController {
  _Controller(_VersionBackend backend) : super(backend: backend);

  @override
  Future<void> checkBackendUpdates({bool silent = false}) async {}
}

class _ArchiveClient implements HttpClient {
  _ArchiveClient(this.archive, this.headers);

  final List<int> archive;
  final HttpHeaders headers;

  @override
  set autoUncompress(bool value) {}

  @override
  set connectionTimeout(Duration? value) {}

  @override
  set findProxy(String Function(Uri url)? f) {}

  @override
  Future<HttpClientRequest> getUrl(Uri url) async =>
      _ArchiveRequest(archive, headers);

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ArchiveRequest implements HttpClientRequest {
  _ArchiveRequest(this.archive, this.headers);

  final List<int> archive;

  @override
  final HttpHeaders headers;

  @override
  Future<HttpClientResponse> close() async => _ArchiveResponse(archive);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ArchiveResponse extends Stream<List<int>> implements HttpClientResponse {
  _ArchiveResponse(this.archive);

  final List<int> archive;

  @override
  int get statusCode => HttpStatus.ok;

  @override
  int get contentLength => archive.length;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => Stream.value(archive).listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Headers implements HttpHeaders {
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'archives are validated before the backend version is published',
    () async {
      final directory = Directory.systemTemp.createTempSync(
        'agy-install-fixture-',
      );
      addTearDown(() => directory.deleteSync(recursive: true));
      final root = Directory(p.join(directory.path, 'backends'));
      final file = File(
        p.join(
          directory.path,
          'package',
          'resources',
          'bin',
          'language_server',
        ),
      )..createSync(recursive: true);
      final archive = File(p.join(directory.path, 'package.tar.gz'));
      const release = HubReleaseInfo(
        version: '2.1.0',
        executionId: 'exec-fixture',
      );

      Future<String> install() async {
        final result = await Process.run('tar', [
          '-czf',
          archive.path,
          '-C',
          directory.path,
          'package',
        ]);
        expect(result.exitCode, 0, reason: result.stderr.toString());
        final bytes = archive.readAsBytesSync();
        return HttpOverrides.runZoned(
          () => installLanguageServerVersion(
            release,
            managedRootOverride: root,
            signatureCommandRunner: (executable, args, {environment}) async {
              fail('Linux installation invoked a signature verifier: $executable');
            },
          ),
          createHttpClient: (_) => _ArchiveClient(bytes, _Headers()),
        );
      }

      file.writeAsStringSync('invalid binary');
      await expectLater(install(), throwsFormatException);
      expect(
        Directory(p.join(root.path, release.version)).existsSync(),
        isFalse,
      );
      expect(scanInstalledBackends(managedRootOverride: root), isEmpty);

      File('/bin/true').copySync(file.path);
      final path = await install();
      expect(
        path,
        p.join(root.path, release.version, languageServerBinaryName()),
      );
      expect(
        scanInstalledBackends(managedRootOverride: root).single.version,
        release.version,
      );
      expect((await Process.run(path, const [])).exitCode, 0);
    },
    skip: !Platform.isLinux ? 'Requires Linux tar and /bin/true' : false,
    tags: const ['system'],
  );

  test(
    'a confirmed binary switch updates the detected version immediately',
    () async {
      final root = Directory.systemTemp.createTempSync('agy-backends-test-');
      addTearDown(() => root.deleteSync(recursive: true));
      String install(String version) {
        final dir = Directory(p.join(root.path, version))..createSync();
        File(p.join(dir.path, 'version.txt')).writeAsStringSync(version);
        return (File(
          p.join(dir.path, languageServerBinaryName()),
        )..writeAsStringSync('stub')).path;
      }

      final first = install('1.0.0');
      final second = install('2.0.0');
      final controller = _Controller(_VersionBackend(first));
      addTearDown(controller.dispose);
      await controller.initialize();

      expect(controller.backendUpdateStatus.currentVersion, '1.0.0');
      await controller.switchBackendBinary(second);
      expect(controller.activeBackendBinaryPath, second);
      expect(controller.backendUpdateStatus.currentVersion, '2.0.0');
    },
  );

  test('empty and unfinished managed versions are absent even when explicitly supplied', () {
    final root = Directory.systemTemp.createTempSync('agy-backends-test-');
    addTearDown(() => root.deleteSync(recursive: true));
    final emptyDir = Directory(p.join(root.path, '1.2.3'))..createSync();
    final empty = File(p.join(emptyDir.path, languageServerBinaryName()))
      ..createSync();
    File(p.join(emptyDir.path, 'version.txt')).writeAsStringSync('1.2.3');
    final unfinishedDir = Directory(p.join(root.path, '1.2.4'))..createSync();
    final unfinished = File(
      p.join(unfinishedDir.path, languageServerBinaryName()),
    )..writeAsStringSync('stub');
    final damagedDir = Directory(p.join(root.path, '1.2.5'))..createSync();
    File(p.join(damagedDir.path, languageServerBinaryName()))
        .writeAsStringSync('truncated');
    File(p.join(damagedDir.path, 'version.txt')).writeAsStringSync('1.2.5');
    File(p.join(damagedDir.path, '.install-size')).writeAsStringSync('100');

    expect(
      scanInstalledBackends(
        activeBinaryPath: empty.path,
        discoveredBinaryPath: unfinished.path,
        managedRootOverride: root,
      ),
      isEmpty,
    );
  });

  test(
    'repairs partial backend directory atomically while preserving unrelated files',
    () async {
      final directory = Directory.systemTemp.createTempSync(
        'agy-repair-e2e-',
      );
      addTearDown(() => directory.deleteSync(recursive: true));
      final root = Directory(p.join(directory.path, 'backends'));
      const release = HubReleaseInfo(
        version: '2.1.0',
        executionId: 'exec-fixture',
      );
      final destDir = Directory(p.join(root.path, release.version))
        ..createSync(recursive: true);
      File(p.join(destDir.path, languageServerBinaryName()))
          .writeAsStringSync('broken');
      File(p.join(destDir.path, '.install-size')).writeAsStringSync('999');
      File(p.join(destDir.path, 'version.txt')).writeAsStringSync('2.0.0');
      final unrelated = File(p.join(destDir.path, 'custom.note'))
        ..writeAsStringSync('keep-me');

      final srcBin = File(
        p.join(
          directory.path,
          'package',
          'resources',
          'bin',
          'language_server',
        ),
      )..createSync(recursive: true);
      File('/bin/true').copySync(srcBin.path);
      final archive = File(p.join(directory.path, 'package.tar.gz'));
      final tarResult = await Process.run('tar', [
        '-czf',
        archive.path,
        '-C',
        directory.path,
        'package',
      ]);
      expect(tarResult.exitCode, 0, reason: tarResult.stderr.toString());
      final bytes = archive.readAsBytesSync();

      final installedPath = await HttpOverrides.runZoned(
        () => installLanguageServerVersion(release, managedRootOverride: root),
        createHttpClient: (_) => _ArchiveClient(bytes, _Headers()),
      );

      expect(
        installedPath,
        p.join(destDir.path, languageServerBinaryName()),
      );
      expect(unrelated.readAsStringSync(), 'keep-me');
      expect(
        scanInstalledBackends(managedRootOverride: root).single.version,
        release.version,
      );
      expect((await Process.run(installedPath, const [])).exitCode, 0);
      expect(
        root.listSync().where(
          (e) =>
              p.basename(e.path).startsWith('.agy-backend-') ||
              p.basename(e.path).startsWith('.agy-repair-backup-'),
        ),
        isEmpty,
      );
    },
    skip: !Platform.isLinux ? 'Requires Linux tar and /bin/true' : false,
    tags: const ['system'],
  );

  test(
    'commitPreparedBackend rolls back Phase 2 move failure without partial state',
    () {
      final root = Directory.systemTemp.createTempSync('agy-rollback-p2-');
      addTearDown(() => root.deleteSync(recursive: true));
      final destDir = Directory(p.join(root.path, '2.1.0'))..createSync();
      final binName = languageServerBinaryName();
      File(p.join(destDir.path, binName)).writeAsStringSync('old-bin');
      File(p.join(destDir.path, 'version.txt')).writeAsStringSync('2.0.0');
      final unrelated = File(p.join(destDir.path, 'extra.txt'))
        ..writeAsStringSync('keep');

      final staging = root.createTempSync('.agy-staging-');
      final prepared = Directory(p.join(staging.path, '2.1.0'))..createSync();
      File(p.join(prepared.path, binName))
          .writeAsStringSync('new-binary-content');
      File(p.join(prepared.path, '.install-size')).writeAsStringSync('18');
      File(p.join(prepared.path, 'version.txt')).writeAsStringSync('2.1.0');

      expect(
        () => commitPreparedBackend(
          prepared: prepared,
          destDir: destDir,
          binName: binName,
          backupParent: root,
          moveFile: (source, destinationPath) {
            if (p.isWithin(prepared.path, source.path) &&
                p.basename(destinationPath) == 'version.txt') {
              File(destinationPath).writeAsStringSync('partial-corrupt');
              throw const FileSystemException('simulated write failure');
            }
            source.renameSync(destinationPath);
          },
        ),
        throwsA(isA<FileSystemException>()),
      );

      expect(
        File(p.join(destDir.path, binName)).readAsStringSync(),
        'old-bin',
      );
      expect(
        File(p.join(destDir.path, 'version.txt')).readAsStringSync(),
        '2.0.0',
      );
      expect(File(p.join(destDir.path, '.install-size')).existsSync(), isFalse);
      expect(unrelated.readAsStringSync(), 'keep');
      expect(
        root.listSync().where(
          (e) => p.basename(e.path).startsWith('.agy-repair-backup-'),
        ),
        isEmpty,
      );
    },
  );

  test('commitPreparedBackend rolls back Phase 1 backup failure', () {
    final root = Directory.systemTemp.createTempSync('agy-rollback-p1-');
    addTearDown(() => root.deleteSync(recursive: true));
    final destDir = Directory(p.join(root.path, '2.1.0'))..createSync();
    final binName = languageServerBinaryName();
    File(p.join(destDir.path, binName)).writeAsStringSync('old-bin');
    File(p.join(destDir.path, '.install-size')).writeAsStringSync('7');
    File(p.join(destDir.path, 'version.txt')).writeAsStringSync('2.0.0');

    final staging = root.createTempSync('.agy-staging-');
    final prepared = Directory(p.join(staging.path, '2.1.0'))..createSync();
    File(p.join(prepared.path, binName)).writeAsStringSync('new-bin');
    File(p.join(prepared.path, '.install-size')).writeAsStringSync('7');
    File(p.join(prepared.path, 'version.txt')).writeAsStringSync('2.1.0');

    expect(
      () => commitPreparedBackend(
        prepared: prepared,
        destDir: destDir,
        binName: binName,
        backupParent: root,
        moveFile: (source, destinationPath) {
          if (!p.isWithin(prepared.path, source.path) &&
              p.basename(destinationPath) == '.install-size') {
            throw const FileSystemException('simulated backup failure');
          }
          source.renameSync(destinationPath);
        },
      ),
      throwsA(isA<FileSystemException>()),
    );

    expect(File(p.join(destDir.path, binName)).readAsStringSync(), 'old-bin');
    expect(File(p.join(destDir.path, '.install-size')).readAsStringSync(), '7');
    expect(
      File(p.join(destDir.path, 'version.txt')).readAsStringSync(),
      '2.0.0',
    );
    expect(
      root.listSync().where(
        (e) => p.basename(e.path).startsWith('.agy-repair-backup-'),
      ),
      isEmpty,
    );
  });

  test(
    'installLanguageServerVersion and commitPreparedBackend refuse symlinks',
    () async {
      final tmp = Directory.systemTemp.createTempSync('agy-symlink-refuse-');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final binName = languageServerBinaryName();
      const release = HubReleaseInfo(
        version: '2.1.0',
        executionId: 'exec-fixture',
      );

      // 1. Symlinked destDir pointing to an external directory.
      final root1 = Directory(p.join(tmp.path, 'root1'))..createSync();
      final outside = Directory(p.join(tmp.path, 'outside'))..createSync();
      File(p.join(outside.path, 'version.txt')).writeAsStringSync('2.1.0');
      File(p.join(outside.path, binName)).writeAsStringSync('stub');
      File(p.join(outside.path, '.install-size')).writeAsStringSync('4');
      Link(p.join(root1.path, release.version)).createSync(outside.path);

      expect(scanInstalledBackends(managedRootOverride: root1), isEmpty);
      await expectLater(
        HttpOverrides.runZoned(
          () => installLanguageServerVersion(
            release,
            managedRootOverride: root1,
          ),
          createHttpClient: (_) =>
              throw StateError('network should not be reached'),
        ),
        throwsA(isA<FileSystemException>()),
      );

      // 2. Dangling symlink destDir.
      final root2 = Directory(p.join(tmp.path, 'root2'))..createSync();
      Link(
        p.join(root2.path, release.version),
      ).createSync(p.join(tmp.path, 'missing'));
      await expectLater(
        HttpOverrides.runZoned(
          () => installLanguageServerVersion(
            release,
            managedRootOverride: root2,
          ),
          createHttpClient: (_) =>
              throw StateError('network should not be reached'),
        ),
        throwsA(isA<FileSystemException>()),
      );

      // 3. Real destDir containing symlinked target files during repair.
      final victim = File(p.join(tmp.path, 'victim.txt'))
        ..writeAsStringSync('do-not-clobber');
      for (final targetName in [binName, '.install-size', 'version.txt']) {
        final root = Directory(p.join(tmp.path, 'root-$targetName'))
          ..createSync();
        final destDir = Directory(p.join(root.path, release.version))
          ..createSync();
        Link(p.join(destDir.path, targetName)).createSync(victim.path);
        await expectLater(
          HttpOverrides.runZoned(
            () => installLanguageServerVersion(
              release,
              managedRootOverride: root,
            ),
            createHttpClient: (_) =>
                throw StateError('network should not be reached'),
          ),
          throwsA(isA<FileSystemException>()),
        );
      }
      expect(victim.readAsStringSync(), 'do-not-clobber');

      // 4. commitPreparedBackend directly refuses a dangling symlink target.
      final root4 = Directory(p.join(tmp.path, 'root4'))..createSync();
      final dest4 = Directory(p.join(root4.path, '2.1.0'))..createSync();
      final existingBin = File(p.join(dest4.path, binName))
        ..writeAsStringSync('keep-old');
      Link(
        p.join(dest4.path, 'version.txt'),
      ).createSync(p.join(tmp.path, 'missing-target'));
      final staged4 = Directory(p.join(tmp.path, 'staged4'))..createSync();
      File(p.join(staged4.path, binName)).writeAsStringSync('new-bin');
      File(p.join(staged4.path, '.install-size')).writeAsStringSync('7');
      File(p.join(staged4.path, 'version.txt')).writeAsStringSync('2.1.0');

      expect(
        () => commitPreparedBackend(
          prepared: staged4,
          destDir: dest4,
          binName: binName,
          backupParent: root4,
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(existingBin.readAsStringSync(), 'keep-old');
    },
    skip: Platform.isWindows ? 'Requires POSIX symlink semantics' : false,
  );

  test(
    'findExtractedLanguageServer never traverses DMG symlinks or symlinked binaries',
    () {
      final tmp = Directory.systemTemp.createTempSync('agy-dmg-symlink-');
      addTearDown(() => tmp.deleteSync(recursive: true));

      final mnt = Directory(p.join(tmp.path, 'mnt'))..createSync();
      final hostApps = Directory(p.join(tmp.path, 'hostApps'))..createSync();
      final hostBin = File(
        p.join(
          hostApps.path,
          'Antigravity.app',
          'Contents',
          'Resources',
          'bin',
          'language_server',
        ),
      )..createSync(recursive: true);
      hostBin.writeAsStringSync('host-old');

      // Simulated DMG root Applications -> /Applications symlink.
      Link(p.join(mnt.path, 'Applications')).createSync(hostApps.path);

      // Symlinked binary inside DMG bundle.
      final linkedParent = Directory(
        p.join(mnt.path, 'Linked.app', 'Contents', 'Resources', 'bin'),
      )..createSync(recursive: true);
      Link(p.join(linkedParent.path, 'language_server')).createSync(hostBin.path);

      // Regular file outside Resources/bin.
      File(
        p.join(
          mnt.path,
          'Antigravity.app',
          'Contents',
          'Resources',
          'app',
          'language_server',
        ),
      )
        ..createSync(recursive: true)
        ..writeAsStringSync('wrong-dir');

      expect(
        findExtractedLanguageServer(mnt, macOsBundleLayout: true),
        isNull,
      );

      final realBin = File(
        p.join(
          mnt.path,
          'Antigravity.app',
          'Contents',
          'Resources',
          'bin',
          'language_server',
        ),
      )
        ..createSync(recursive: true)
        ..writeAsStringSync('dmg-real');

      expect(
        findExtractedLanguageServer(mnt, macOsBundleLayout: true)?.path,
        realBin.path,
      );
    },
    skip: Platform.isWindows ? 'Requires POSIX symlink semantics' : false,
  );

  test(
    'Linux archive extraction ignores symlinked language_server entries',
    () async {
      final directory = Directory.systemTemp.createTempSync('agy-tar-symlink-');
      addTearDown(() => directory.deleteSync(recursive: true));
      final root = Directory(p.join(directory.path, 'backends'));
      const release = HubReleaseInfo(
        version: '2.1.0',
        executionId: 'exec-fixture',
      );
      final binParent = Directory(
        p.join(directory.path, 'package', 'resources', 'bin'),
      )..createSync(recursive: true);
      Link(p.join(binParent.path, 'language_server')).createSync('/bin/true');

      final archive = File(p.join(directory.path, 'package.tar.gz'));
      final tarResult = await Process.run('tar', [
        '-czf',
        archive.path,
        '-C',
        directory.path,
        'package',
      ]);
      expect(tarResult.exitCode, 0, reason: tarResult.stderr.toString());
      final bytes = archive.readAsBytesSync();

      await expectLater(
        HttpOverrides.runZoned(
          () => installLanguageServerVersion(release, managedRootOverride: root),
          createHttpClient: (_) => _ArchiveClient(bytes, _Headers()),
        ),
        throwsA(anyOf(isStateError, isFormatException)),
      );
      expect(
        Directory(p.join(root.path, release.version)).existsSync(),
        isFalse,
      );
    },
    skip: !Platform.isLinux ? 'Requires Linux tar and POSIX symlinks' : false,
    tags: const ['system'],
  );

  test(
    'windowsSevenZipCandidates and findSevenZipWindows reject bare 7z and relative PATH entries',
    () {
      final candidates = windowsSevenZipCandidates(
        environment: {
          'ProgramFiles': r'D:\Program Files',
          'ProgramW6432': r'D:\ProgramW64',
          'ProgramFiles(x86)': r'D:\Program Files (x86)',
          'LOCALAPPDATA': r'C:\Users\alice\AppData\Local',
          'Path':
              r';.;..;rel\bin;\rootRel;C:driveRel;"D:\Tools\7z";E:\Bin\;D:\Program Files\7-Zip',
        },
        pathContext: p.windows,
      );

      expect(candidates, [
        r'D:\Program Files\7-Zip\7z.exe',
        r'D:\ProgramW64\7-Zip\7z.exe',
        r'D:\Program Files (x86)\7-Zip\7z.exe',
        r'C:\Users\alice\AppData\Local\Programs\7-Zip\7z.exe',
        r'C:\Users\alice\AppData\Local\Microsoft\WindowsApps\7z.exe',
        r'D:\Tools\7z\7z.exe',
        r'E:\Bin\7z.exe',
      ]);
      expect(candidates, isNot(contains('7z')));
      expect(candidates, isNot(contains('7z.exe')));

      final poisoned = windowsSevenZipCandidates(
        environment: {
          'ProgramFiles': '.',
          'ProgramFiles(x86)': r'relative\x86',
          'LOCALAPPDATA': 'relative',
          'PATH': r';.;..\tools;7z;.',
        },
        pathContext: p.windows,
      );
      expect(poisoned, [
        r'C:\Program Files\7-Zip\7z.exe',
        r'C:\Program Files (x86)\7-Zip\7z.exe',
      ]);

      final probed = <String>[];
      final discovered = findSevenZipWindows(
        environment: {
          'ProgramFiles': r'D:\Program Files',
          'PATH': r'.;C:\CustomTools',
        },
        pathContext: p.windows,
        probeExecutable: (exe) {
          probed.add(exe);
          return exe == r'C:\CustomTools\7z.exe';
        },
      );
      expect(discovered, r'C:\CustomTools\7z.exe');
      expect(probed, [
        r'D:\Program Files\7-Zip\7z.exe',
        r'C:\Program Files (x86)\7-Zip\7z.exe',
        r'C:\CustomTools\7z.exe',
      ]);
    },
  );

  test(
    'findSevenZipWindows executes only explicit absolute binaries on POSIX test harness',
    () async {
      final tmp = Directory.systemTemp.createTempSync('agy-7z-discovery-');
      addTearDown(() => tmp.deleteSync(recursive: true));

      final progDir = Directory(p.join(tmp.path, 'ProgramFiles'));
      Directory(p.join(progDir.path, '7-Zip')).createSync(recursive: true);
      final progExe = File(p.join(progDir.path, '7-Zip', '7z.exe'));
      File('/bin/true').copySync(progExe.path);
      final chmodProg = await Process.run('chmod', ['+x', progExe.path]);
      expect(chmodProg.exitCode, 0, reason: chmodProg.stderr.toString());

      final pathDir = Directory(p.join(tmp.path, 'pathbin'))..createSync();
      final pathExe = File(p.join(pathDir.path, '7z.exe'));
      File('/bin/true').copySync(pathExe.path);
      final chmodPath = await Process.run('chmod', ['+x', pathExe.path]);
      expect(chmodPath.exitCode, 0, reason: chmodPath.stderr.toString());

      expect(
        findSevenZipWindows(
          environment: {
            'ProgramFiles': progDir.path,
            'PATH': '.:relative:${pathDir.path}',
          },
          pathContext: p.posix,
          pathSeparator: ':',
        ),
        progExe.path,
      );

      expect(
        findSevenZipWindows(
          environment: {'PATH': '.:relative:${pathDir.path}'},
          pathContext: p.posix,
          pathSeparator: ':',
        ),
        pathExe.path,
      );

      expect(
        findSevenZipWindows(
          environment: {'PATH': '.:relative:'},
          pathContext: p.posix,
          pathSeparator: ':',
        ),
        isNull,
      );
    },
    skip: !Platform.isLinux ? 'Requires Linux /bin/true and chmod' : false,
    tags: const ['system'],
  );
}
