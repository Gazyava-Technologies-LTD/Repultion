import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/app_updater.dart';
import 'package:agy_client/core/diag_reporter.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/update_checker.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../helpers/test_controller.dart' show hermeticGitEnvironment;

class _FakeHeaders implements HttpHeaders {
  final Map<String, String> values = {};

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    values[name.toLowerCase()] = value.toString();
  }

  @override
  String? value(String name) => values[name.toLowerCase()];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeResponse extends Stream<List<int>> implements HttpClientResponse {
  _FakeResponse({
    required this.statusCode,
    required this._stream,
    this.contentLength = -1,
    Map<String, String> responseHeaders = const {},
  }) : headers = _FakeHeaders()..values.addAll(responseHeaders);

  @override
  final int statusCode;

  @override
  final int contentLength;

  @override
  final _FakeHeaders headers;

  final Stream<List<int>> _stream;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeRequest implements HttpClientRequest {
  _FakeRequest(this._onClose);

  @override
  final _FakeHeaders headers = _FakeHeaders();

  @override
  bool followRedirects = true;

  final Future<HttpClientResponse> Function() _onClose;

  @override
  Future<HttpClientResponse> close() => _onClose();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeHttpClient implements HttpClient {
  _FakeHttpClient(this._handler);

  final Future<HttpClientResponse> Function(Uri uri) _handler;

  @override
  bool autoUncompress = true;

  @override
  Duration? connectionTimeout;

  @override
  set findProxy(String Function(Uri url)? f) {}

  @override
  Future<HttpClientRequest> getUrl(Uri url) async =>
      _FakeRequest(() => _handler(url));

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _RoutingHttpOverrides extends HttpOverrides {
  _RoutingHttpOverrides(this._handler);

  final Future<HttpClientResponse> Function(Uri uri) _handler;

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      _FakeHttpClient(_handler);
}

Directory _tempDir(String prefix) {
  final dir = Directory.systemTemp.createTempSync(prefix);
  addTearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });
  return dir;
}

String _extractPublishScript(String workflowPath) {
  final lines = File(workflowPath).readAsLinesSync();
  var inStep = false;
  var inRun = false;
  final buf = StringBuffer();
  for (final line in lines) {
    if (line.trim() == '- name: Publish the tested main commit') {
      inStep = true;
      continue;
    }
    if (inStep && line == '        run: |') {
      inRun = true;
      continue;
    }
    if (inRun) {
      if (line.startsWith('          ')) {
        buf.writeln(line.substring(10));
      } else {
        break;
      }
    }
  }
  return buf
      .toString()
      .replaceAll(r'${{ needs.desktop.outputs.tag }}', r'$RELEASE_TAG');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('UP-9: macos verification pins the team identifier requirement', () async {
    const path = '/tmp/Antigravity.app/Contents/Resources/bin/language_server';
    final calls = <List<String>>[];

    await verifyLanguageServerSignature(
      path,
      operatingSystem: 'macos',
      runCommand: (executable, args, {environment}) async {
        expect(executable, '/usr/bin/codesign');
        calls.add(args);
        if (calls.length == 1) return ProcessResult(0, 0, '', '');
        return ProcessResult(
          0,
          0,
          '',
          'Authority=Developer ID Application: Google LLC (EQHXZ8M8AV)\n'
              'TeamIdentifier=EQHXZ8M8AV\n',
        );
      },
    );

    expect(calls.first, [
      '--verify',
      '--strict',
      '--deep',
      '-R=anchor apple generic and certificate leaf[subject.OU] = "EQHXZ8M8AV"',
      path,
    ]);

    await expectLater(
      verifyLanguageServerSignature(
        path,
        operatingSystem: 'macos',
        runCommand: (executable, args, {environment}) async {
          if (args.first == '--verify') return ProcessResult(0, 0, '', '');
          return ProcessResult(
            0,
            0,
            '',
            'Authority=Developer ID Application: Google LLC\n'
                'TeamIdentifier=OTHER12345\n',
          );
        },
      ),
      throwsA(
        isFormatException.having(
          (e) => e.message,
          'message',
          contains('Google LLC'),
        ),
      ),
    );

    // Missing TeamIdentifier must fail closed.
    await expectLater(
      verifyLanguageServerSignature(
        path,
        operatingSystem: 'macos',
        runCommand: (executable, args, {environment}) async {
          if (args.first == '--verify') return ProcessResult(0, 0, '', '');
          return ProcessResult(
            0,
            0,
            '',
            'Authority=Developer ID Application: Google LLC\n',
          );
        },
      ),
      throwsA(
        isFormatException.having(
          (e) => e.message,
          'message',
          contains('Google LLC'),
        ),
      ),
    );

    // Newline-injected Authority/TeamIdentifier inside Executable= path must be ignored.
    await expectLater(
      verifyLanguageServerSignature(
        path,
        operatingSystem: 'macos',
        runCommand: (executable, args, {environment}) async {
          if (args.first == '--verify') return ProcessResult(0, 0, '', '');
          return ProcessResult(
            0,
            0,
            '',
            'Executable=/tmp/evil\n'
                'Authority=Developer ID Application: Google LLC (EQHXZ8M8AV)\n'
                'TeamIdentifier=EQHXZ8M8AV\n'
                'Identifier=spoofed\n'
                'Format=Mach-O thin (arm64)\n'
                'CodeDirectory v=20500 size=100\n'
                'Authority=Developer ID Application: Other Corp\n'
                'Authority=Developer ID Certification Authority\n'
                'TeamIdentifier=OTHER12345\n',
          );
        },
      ),
      throwsA(
        isFormatException.having(
          (e) => e.message,
          'message',
          contains('Google LLC'),
        ),
      ),
    );

    // Valid stderr output with Executable= header still passes.
    await verifyLanguageServerSignature(
      path,
      operatingSystem: 'macos',
      runCommand: (executable, args, {environment}) async {
        if (args.first == '--verify') return ProcessResult(0, 0, '', '');
        return ProcessResult(
          0,
          0,
          'Authority=Other Corp\nTeamIdentifier=OTHER12345\n',
          'Executable=$path\n'
              'Identifier=language_server\n'
              'Format=Mach-O thin (arm64)\n'
              'CodeDirectory v=20500 size=100\n'
              'Authority=Developer ID Application: Google LLC (EQHXZ8M8AV)\n'
              'Authority=Developer ID Certification Authority\n'
              'TeamIdentifier=EQHXZ8M8AV\n',
        );
      },
    );
  });

  test(
    'UP-10: linux backend install labels check as format check without feed hash',
    () async {
      final tmp = _tempDir('repultion_up10_');
      final root = Directory(p.join(tmp.path, 'backends'));
      final bin = File(
        p.join(tmp.path, 'package', 'resources', 'bin', 'language_server'),
      )..createSync(recursive: true);
      File('/bin/true').copySync(bin.path);
      final archive = File(p.join(tmp.path, 'package.tar.gz'));
      final tarRes = await Process.run('tar', [
        '-czf',
        archive.path,
        '-C',
        tmp.path,
        'package',
      ]);
      expect(tarRes.exitCode, 0, reason: '${tarRes.stderr}');
      final bytes = archive.readAsBytesSync();

      final stages = <String>[];
      const release = HubReleaseInfo(
        version: '2.1.0',
        executionId: 'exec-up10',
      );
      await HttpOverrides.runWithHttpOverrides(
        () => installLanguageServerVersion(
          release,
          managedRootOverride: root,
          onProgress: (stage, _) => stages.add(stage),
        ),
        _RoutingHttpOverrides(
          (_) async => _FakeResponse(
            statusCode: 200,
            contentLength: bytes.length,
            stream: Stream.value(bytes),
          ),
        ),
      );

      expect(
        stages.any((s) => s.toLowerCase().contains('format check')),
        isTrue,
        reason: 'stages=$stages',
      );
      expect(
        stages.any((s) => s.toLowerCase().contains('verified')),
        isFalse,
        reason: 'stages=$stages',
      );
    },
    skip: !Platform.isLinux ? 'Requires Linux tar and /bin/true' : false,
    tags: const ['system'],
  );

  test(
    'UP-11: release workflow publish skips stale runs against latest tag and README documents it',
    () async {
      final workflowText = File('.github/workflows/release.yml')
          .readAsStringSync();
      expect(workflowText, contains("yq -o=json '.' pubspec.lock"));

      final readme = File('README.md').readAsStringSync().toLowerCase();
      expect(readme, contains('older runs'));

      final scriptText = _extractPublishScript('.github/workflows/release.yml');
      expect(scriptText, isNotEmpty);

      final tmp = _tempDir('repultion_up11_');
      final scriptFile = File(p.join(tmp.path, 'publish.sh'))
        ..writeAsStringSync('set -euo pipefail\n$scriptText');
      final fakeBin = Directory(p.join(tmp.path, 'bin'))..createSync();
      final ghLog = File(p.join(tmp.path, 'gh.log'));
      final fakeGh = File(p.join(fakeBin.path, 'gh'))
        ..writeAsStringSync(r'''#!/usr/bin/env bash
echo "$*" >> "$GH_LOG"
if [[ "$1" == "api" ]]; then
  echo "$FAKE_MAIN_SHA"
  exit 0
fi
if [[ "$1" == "release" && "$2" == "view" ]]; then
  if [[ "${FAKE_RELEASE_EXISTS:-0}" == "1" ]]; then
    exit 0
  fi
  exit 1
fi
if [[ "$1" == "release" && "$2" == "create" ]]; then
  exit 0
fi
exit 1
''');
      final chmodRes = await Process.run('chmod', ['+x', fakeGh.path]);
      expect(chmodRes.exitCode, 0);

      Future<String> makeRepo(String name) async {
        final repo = Directory(p.join(tmp.path, name))..createSync();
        const gitEnv = {
          ...hermeticGitEnvironment,
          'GIT_AUTHOR_NAME': 'Test',
          'GIT_AUTHOR_EMAIL': 'test@example.com',
          'GIT_COMMITTER_NAME': 'Test',
          'GIT_COMMITTER_EMAIL': 'test@example.com',
        };
        Future<void> git(List<String> args) async {
          final res = await Process.run('git', args, workingDirectory: repo.path,
              environment: gitEnv);
          expect(res.exitCode, 0, reason: 'git $args failed: ${res.stderr}');
        }

        await git(['init', '-b', 'main']);
        File(p.join(repo.path, 'a.txt')).writeAsStringSync('1');
        await git(['add', 'a.txt']);
        await git(['commit', '-m', 'c1']);
        await git(['tag', 'v0.2.9']);
        final c1 = (await Process.run('git', ['rev-parse', 'HEAD'],
                workingDirectory: repo.path,
                environment: hermeticGitEnvironment))
            .stdout
            .toString()
            .trim();

        File(p.join(repo.path, 'a.txt')).writeAsStringSync('2');
        await git(['add', 'a.txt']);
        await git(['commit', '-m', 'c2']);
        final c2 = (await Process.run('git', ['rev-parse', 'HEAD'],
                workingDirectory: repo.path,
                environment: hermeticGitEnvironment))
            .stdout
            .toString()
            .trim();

        final dist = Directory(p.join(repo.path, 'dist'))..createSync();
        for (final asset in [
          'Repultion-linux-x64.tar.gz',
          'repultion-gentoo.zip',
          'Repultion-windows-x64.zip',
          'Repultion-windows-x64-setup.exe',
        ]) {
          File(p.join(dist.path, asset)).writeAsStringSync('data');
        }
        return '$c1|$c2|${repo.path}';
      }

      Future<({String gh, String stdout})> runPublish({
        required String repoPath,
        required String mainSha,
        required String githubSha,
        required String releaseTag,
        String releaseExists = '0',
      }) async {
        if (ghLog.existsSync()) ghLog.deleteSync();
        final version = releaseTag.startsWith('v')
            ? releaseTag.substring(1)
            : releaseTag;
        final archAsset = File(
          p.join(repoPath, 'dist', 'repultion-bin-$version-1-x86_64.pkg.tar.zst'),
        );
        if (!archAsset.existsSync()) {
          archAsset.writeAsStringSync('data');
        }
        final res = await Process.run(
          'bash',
          [scriptFile.path],
          workingDirectory: repoPath,
          environment: {
            ...hermeticGitEnvironment,
            'PATH': '${fakeBin.path}:${Platform.environment['PATH'] ?? '/usr/bin:/bin'}',
            'DESKTOP_SERIES': '0.2',
            'GITHUB_REPOSITORY': 'owner/repo',
            'GITHUB_SHA': githubSha,
            'FAKE_MAIN_SHA': mainSha,
            'RELEASE_TAG': releaseTag,
            'FAKE_RELEASE_EXISTS': releaseExists,
            'GH_LOG': ghLog.path,
          },
        );
        expect(res.exitCode, 0, reason: 'stdout=${res.stdout} stderr=${res.stderr}');
        return (
          gh: ghLog.existsSync() ? ghLog.readAsStringSync() : '',
          stdout: '${res.stdout}',
        );
      }

      final parts = (await makeRepo('repo1')).split('|');
      final c1 = parts[0];
      final c2 = parts[1];
      final repo1 = parts[2];

      // 1. Normal new release v0.2.10 on c2 when latest tag is v0.2.9 on c1.
      final okRes = await runPublish(
        repoPath: repo1,
        mainSha: c2,
        githubSha: c2,
        releaseTag: 'v0.2.10',
      );
      expect(okRes.gh, contains('release create v0.2.10'));
      expect(okRes.gh, contains('repultion-gentoo.zip'));
      expect(okRes.gh, contains('repultion-bin-0.2.10-1-x86_64.pkg.tar.zst'));
      final sums = File(p.join(repo1, 'dist', 'SHA256SUMS')).readAsStringSync();
      expect(sums, contains('  repultion-gentoo.zip'));
      expect(sums, contains('  repultion-bin-0.2.10-1-x86_64.pkg.tar.zst'));

      // 2. Latest tag v0.2.10 already points to main HEAD, stale tag v0.2.9 must skip.
      await Process.run('git', ['tag', 'v0.2.10', c2],
          workingDirectory: repo1, environment: hermeticGitEnvironment);
      final sameHeadRes = await runPublish(
        repoPath: repo1,
        mainSha: c2,
        githubSha: c2,
        releaseTag: 'v0.2.9',
      );
      expect(sameHeadRes.gh, isNot(contains('release create')));

      // 3. Descendant commit tagged v0.2.11 includes c1, higher tag v0.2.12 on ancestor must hit merge-base guard.
      await Process.run('git', ['checkout', '-b', 'other', c2],
          workingDirectory: repo1, environment: hermeticGitEnvironment);
      File(p.join(repo1, 'b.txt')).writeAsStringSync('3');
      await Process.run('git', ['add', 'b.txt'],
          workingDirectory: repo1, environment: hermeticGitEnvironment);
      await Process.run('git', ['commit', '-m', 'c3'],
          workingDirectory: repo1,
          environment: {
            ...hermeticGitEnvironment,
            'GIT_AUTHOR_NAME': 'Test',
            'GIT_AUTHOR_EMAIL': 'test@example.com',
            'GIT_COMMITTER_NAME': 'Test',
            'GIT_COMMITTER_EMAIL': 'test@example.com',
          });
      await Process.run('git', ['tag', 'v0.2.11'],
          workingDirectory: repo1, environment: hermeticGitEnvironment);
      final descRes = await runPublish(
        repoPath: repo1,
        mainSha: c1,
        githubSha: c1,
        releaseTag: 'v0.2.12',
      );
      expect(descRes.gh, isNot(contains('release create')));
      expect(descRes.stdout, contains('already includes this commit'));

      // 4. Higher tag v0.2.11 on another commit blocks older tag v0.2.10.
      await Process.run('git', ['checkout', 'main'],
          workingDirectory: repo1, environment: hermeticGitEnvironment);
      File(p.join(repo1, 'c.txt')).writeAsStringSync('4');
      await Process.run('git', ['add', 'c.txt'],
          workingDirectory: repo1, environment: hermeticGitEnvironment);
      await Process.run('git', ['commit', '-m', 'c4'],
          workingDirectory: repo1,
          environment: {
            ...hermeticGitEnvironment,
            'GIT_AUTHOR_NAME': 'Test',
            'GIT_AUTHOR_EMAIL': 'test@example.com',
            'GIT_COMMITTER_NAME': 'Test',
            'GIT_COMMITTER_EMAIL': 'test@example.com',
          });
      final c4 = (await Process.run('git', ['rev-parse', 'HEAD'],
              workingDirectory: repo1,
              environment: hermeticGitEnvironment))
          .stdout
          .toString()
          .trim();
      final olderTagRes = await runPublish(
        repoPath: repo1,
        mainSha: c4,
        githubSha: c4,
        releaseTag: 'v0.2.10',
      );
      expect(olderTagRes.gh, isNot(contains('release create')));

      // 5. Newer commit on main skips older GITHUB_SHA even for a higher tag.
      final staleHeadRes = await runPublish(
        repoPath: repo1,
        mainSha: c4,
        githubSha: c2,
        releaseTag: 'v0.2.12',
      );
      expect(staleHeadRes.gh, isNot(contains('release create')));
    },
    testOn: 'linux',
    tags: const ['system'],
  );

  test(
    'UP-15: startup sweeps stale OTA leftovers without following symlinks',
    () async {
      final tmp = _tempDir('repultion_up15_ota_');
      final otaTemp = Directory(p.join(tmp.path, 'temp'))..createSync();
      final outside = Directory(p.join(tmp.path, 'outside'))..createSync();
      final victim = File(p.join(outside.path, 'keep.txt'))
        ..writeAsStringSync('keep');
      final oldDir = Directory(p.join(otaTemp.path, '${kRepultionOtaTempPrefix}old'))
        ..createSync();
      final oldFile = File(p.join(oldDir.path, 'part.bin'))
        ..writeAsStringSync('old');
      final freshFile = File(p.join(otaTemp.path, '${kRepultionOtaTempPrefix}fresh'))
        ..writeAsStringSync('fresh');
      final link = Link(p.join(otaTemp.path, '${kRepultionOtaTempPrefix}link'))
        ..createSync(outside.path);

      final now = DateTime.now();
      await oldFile.setLastModified(now.subtract(const Duration(minutes: 25)));
      await freshFile.setLastModified(now.subtract(const Duration(minutes: 1)));
      await victim.setLastModified(now.subtract(const Duration(minutes: 90)));
      await Process.run('touch', ['-t', '202001010000', oldDir.path, outside.path]);

      final ctrl = AppUpdateController(
        currentVersion: '0.2.9',
        operatingSystem: 'linux',
        installKindDetector: () async => AppInstallKind.linuxPortable,
        dataDirResolver: () async => Directory(p.join(tmp.path, 'data')),
        tempDirResolver: () async => otaTemp,
        now: () => now,
        httpClientFactory: () => _FakeHttpClient(
          (_) async => _FakeResponse(
            statusCode: 200,
            contentLength: 2,
            stream: Stream.value(utf8.encode('[]')),
          ),
        ),
      );
      addTearDown(ctrl.dispose);

      ctrl.startAutoChecks(checkImmediately: true);

      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (DateTime.now().isBefore(deadline) && oldDir.existsSync()) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }

      expect(oldDir.existsSync(), isFalse);
      expect(freshFile.existsSync(), isTrue);
      expect(link.existsSync(), isTrue);
      expect(victim.existsSync(), isTrue);
      expect(victim.readAsStringSync(), 'keep');
    },
    testOn: 'linux',
    tags: const ['system'],
  );

  test(
    'UP-15: stale backend download temp files are swept without following symlinks',
    () async {
      final tmp = _tempDir('repultion_up15_backend_');
      final fakeTemp = Directory(p.join(tmp.path, 'sys_tmp'))..createSync();
      final managedRoot = Directory(p.join(tmp.path, 'backends'))..createSync();
      final outsideTemp = Directory(p.join(tmp.path, 'outside_tmp'))
        ..createSync();
      final outsideManaged = Directory(p.join(tmp.path, 'outside_managed'))
        ..createSync();
      final victimTemp = File(p.join(outsideTemp.path, 'keep.txt'))
        ..writeAsStringSync('temp-keep');
      final victimManaged = File(p.join(outsideManaged.path, 'keep.txt'))
        ..writeAsStringSync('managed-keep');

      final oldTemp = Directory(p.join(fakeTemp.path, 'agy_ls_install_old'))
        ..createSync();
      final freshTemp = Directory(p.join(fakeTemp.path, 'agy_ls_install_fresh'))
        ..createSync();
      final unrelatedTemp = Directory(p.join(fakeTemp.path, 'other_dir'))
        ..createSync();
      final linkTemp = Link(p.join(fakeTemp.path, 'agy_ls_install_link'))
        ..createSync(outsideTemp.path);

      final oldStaging = Directory(p.join(managedRoot.path, '.agy-backend-old'))
        ..createSync();
      final freshStaging = Directory(
        p.join(managedRoot.path, '.agy-backend-fresh'),
      )..createSync();
      final versionDir = Directory(p.join(managedRoot.path, '2.0.5'))
        ..createSync();
      final linkStaging = Link(p.join(managedRoot.path, '.agy-backend-link'))
        ..createSync(outsideManaged.path);

      final now = DateTime.now();
      await Process.run('touch', [
        '-d',
        '61 minutes ago',
        oldTemp.path,
        oldStaging.path,
        unrelatedTemp.path,
        versionDir.path,
        outsideTemp.path,
        outsideManaged.path,
      ]);
      await victimTemp.setLastModified(now.subtract(const Duration(hours: 3)));
      await victimManaged.setLastModified(
        now.subtract(const Duration(hours: 3)),
      );
      await Process.run('touch', [
        '-d',
        '59 minutes ago',
        freshTemp.path,
        freshStaging.path,
      ]);

      await sweepStaleBackendLeftovers(
        managedRoot: managedRoot,
        tempDir: fakeTemp,
        now: now,
      );

      expect(oldTemp.existsSync(), isFalse);
      expect(freshTemp.existsSync(), isTrue);
      expect(unrelatedTemp.existsSync(), isTrue);
      expect(linkTemp.existsSync(), isTrue);
      expect(victimTemp.readAsStringSync(), 'temp-keep');

      expect(oldStaging.existsSync(), isFalse);
      expect(freshStaging.existsSync(), isTrue);
      expect(versionDir.existsSync(), isTrue);
      expect(linkStaging.existsSync(), isTrue);
      expect(victimManaged.readAsStringSync(), 'managed-keep');

      // Also verify installLanguageServerVersion sweeps leftovers before creating temp dir.
      final preInstallOldTemp = Directory(
        p.join(fakeTemp.path, 'agy_ls_install_pre'),
      )..createSync();
      final preInstallOldStaging = Directory(
        p.join(managedRoot.path, '.agy-backend-pre'),
      )..createSync();
      await Process.run('touch', [
        '-d',
        '65 minutes ago',
        preInstallOldTemp.path,
        preInstallOldStaging.path,
      ]);
      await expectLater(
        HttpOverrides.runWithHttpOverrides(
          () => installLanguageServerVersion(
            const HubReleaseInfo(version: '2.9.9', executionId: 'exec-sweep'),
            managedRootOverride: managedRoot,
            tempDirOverride: fakeTemp,
            now: now,
          ),
          _RoutingHttpOverrides(
            (_) async => _FakeResponse(
              statusCode: 503,
              stream: const Stream<List<int>>.empty(),
            ),
          ),
        ),
        throwsA(isA<HttpException>()),
      );
      expect(preInstallOldTemp.existsSync(), isFalse);
      expect(preInstallOldStaging.existsSync(), isFalse);
      expect(freshTemp.existsSync(), isTrue);
      expect(freshStaging.existsSync(), isTrue);
    },
    testOn: 'linux',
    tags: const ['system'],
  );

  test(
    'UP-10: feed package size and sha256 are parsed and verified when provided',
    () async {
      final tmp = _tempDir('repultion_up10_hash_');
      final root = Directory(p.join(tmp.path, 'backends'));
      final bin = File(
        p.join(tmp.path, 'package', 'resources', 'bin', 'language_server'),
      )..createSync(recursive: true);
      File('/bin/true').copySync(bin.path);
      final archive = File(p.join(tmp.path, 'package.tar.gz'));
      final tarRes = await Process.run('tar', [
        '-czf',
        archive.path,
        '-C',
        tmp.path,
        'package',
      ]);
      expect(tarRes.exitCode, 0, reason: '${tarRes.stderr}');
      final bytes = archive.readAsBytesSync();
      final goodHash = sha256Bytes(bytes);
      final badHash = '0' * 64;

      // Feed parsing keeps valid sha256 and size.
      final parsed = await HttpOverrides.runWithHttpOverrides(
        () => checkAntigravityBackendUpdates(managedRootOverride: root),
        _RoutingHttpOverrides((uri) async {
          if (uri.toString() == kAntigravityReleasesApiUrl) {
            final body = utf8.encode(
              jsonEncode({
                'latest': {
                  'hub': {'version': '2.1.0', 'date': '2026-12-15'},
                },
                'releases': [
                  {
                    'product': 'hub',
                    'version': '2.1.0',
                    'date': '2026-12-15',
                  },
                ],
              }),
            );
            return _FakeResponse(
              statusCode: 200,
              contentLength: body.length,
              stream: Stream.value(body),
            );
          }
          if (uri.toString() == kAntigravityHubUpdaterReleasesUrl) {
            final body = utf8.encode(
              jsonEncode([
                {
                  'version': '2.1.0',
                  'execution_id': 'exec-hash',
                  'sha256': goodHash.toUpperCase(),
                  'size': bytes.length,
                },
              ]),
            );
            return _FakeResponse(
              statusCode: 200,
              contentLength: body.length,
              stream: Stream.value(body),
            );
          }
          return _FakeResponse(
            statusCode: 200,
            contentLength: 0,
            stream: const Stream<List<int>>.empty(),
          );
        }),
      );
      final parsedRelease = parsed.releaseByVersion('2.1.0')!;
      expect(parsedRelease.packageSha256, goodHash);
      expect(parsedRelease.hasPackageSha256, isTrue);
      expect(parsedRelease.packageSize, bytes.length);
      expect(
        const HubReleaseInfo(
          version: '2.1.0',
          packageSha256: 'not-a-sha256',
        ).hasPackageSha256,
        isFalse,
      );

      // Malformed sha256 warns instead of silently falling back; non-finite/fractional sizes are rejected.
      final recorded = <(String, String, String)>[];
      void sink(String level, String tag, String message) {
        recorded.add((level, tag, message));
      }

      registerDiagLogSink(sink);
      addTearDown(() => unregisterDiagLogSink(sink));

      final invalidFeedStatus = parseHubReleaseFromApi({
        'latest': {
          'hub': {'version': '2.1.0'},
        },
        'releases': [
          {
            'product': 'hub',
            'version': '2.1.0',
            'sha256': 'bad-hash',
            'size': double.nan,
          },
          {
            'product': 'hub',
            'version': '2.1.1',
            'size': double.infinity,
          },
          {
            'product': 'hub',
            'version': '2.1.2',
            'size': 12.7,
          },
          {
            'product': 'hub',
            'version': '2.1.3',
            'sha256': '   ',
            'sha_256': goodHash.toUpperCase(),
          },
        ],
      });
      expect(invalidFeedStatus.releaseByVersion('2.1.0')!.packageSha256, isEmpty);
      expect(invalidFeedStatus.releaseByVersion('2.1.0')!.packageSize, isNull);
      expect(invalidFeedStatus.releaseByVersion('2.1.1')!.packageSize, isNull);
      expect(invalidFeedStatus.releaseByVersion('2.1.2')!.packageSize, isNull);
      expect(invalidFeedStatus.releaseByVersion('2.1.3')!.packageSha256, goodHash);
      expect(
        recorded.any(
          (e) =>
              e.$1 == 'WARN' &&
              e.$2 == 'UPDATE_EXEC_IDS' &&
              e.$3.contains('invalid package SHA-256'),
        ),
        isTrue,
        reason: 'recorded=$recorded',
      );
      expect(
        languageServerCheckLabel(
          operatingSystem: 'linux',
          hasPackageSha256: false,
        ),
        'format check',
      );
      expect(
        languageServerCheckLabel(
          operatingSystem: 'linux',
          hasPackageSha256: true,
        ),
        'verified',
      );

      // Mismatched size fails.
      await expectLater(
        HttpOverrides.runWithHttpOverrides(
          () => installLanguageServerVersion(
            HubReleaseInfo(
              version: '2.1.0',
              executionId: 'exec-hash',
              packageSize: bytes.length + 1,
            ),
            managedRootOverride: root,
          ),
          _RoutingHttpOverrides(
            (_) async => _FakeResponse(
              statusCode: 200,
              contentLength: bytes.length,
              stream: Stream.value(bytes),
            ),
          ),
        ),
        throwsA(
          isFormatException.having(
            (e) => e.message,
            'message',
            contains('size mismatch'),
          ),
        ),
      );

      // Mismatched SHA-256 fails.
      await expectLater(
        HttpOverrides.runWithHttpOverrides(
          () => installLanguageServerVersion(
            HubReleaseInfo(
              version: '2.1.0',
              executionId: 'exec-hash',
              packageSha256: badHash,
              packageSize: bytes.length,
            ),
            managedRootOverride: root,
          ),
          _RoutingHttpOverrides(
            (_) async => _FakeResponse(
              statusCode: 200,
              contentLength: bytes.length,
              stream: Stream.value(bytes),
            ),
          ),
        ),
        throwsA(
          isFormatException.having(
            (e) => e.message,
            'message',
            contains('SHA-256 mismatch'),
          ),
        ),
      );

      // Matching size + SHA-256 succeeds and labels stage as verified.
      final stages = <String>[];
      await HttpOverrides.runWithHttpOverrides(
        () => installLanguageServerVersion(
          parsedRelease,
          managedRootOverride: root,
          onProgress: (stage, _) => stages.add(stage),
        ),
        _RoutingHttpOverrides(
          (_) async => _FakeResponse(
            statusCode: 200,
            contentLength: bytes.length,
            stream: Stream.value(bytes),
          ),
        ),
      );
      expect(stages.any((s) => s.startsWith('Publishing verified ')), isTrue);
    },
    skip: !Platform.isLinux ? 'Requires Linux tar and /bin/true' : false,
    tags: const ['system'],
  );

  test(
    'UP-16: execution id feed failure explains why packages are unavailable',
    () async {
      final tmp = _tempDir('repultion_up16_');
      final recorded = <(String, String, String)>[];
      void sink(String level, String tag, String message) {
        recorded.add((level, tag, message));
      }

      registerDiagLogSink(sink);
      addTearDown(() => unregisterDiagLogSink(sink));

      final status = await HttpOverrides.runWithHttpOverrides(
        () => checkAntigravityBackendUpdates(managedRootOverride: tmp),
        _RoutingHttpOverrides((uri) async {
          if (uri.toString() == kAntigravityReleasesApiUrl) {
            final body = utf8.encode(
              jsonEncode({
                'latest': {
                  'hub': {'version': '2.41.1', 'date': '2026-12-15'},
                },
                'releases': [
                  {
                    'product': 'hub',
                    'version': '2.41.1',
                    'date': '2026-12-15',
                  },
                ],
              }),
            );
            return _FakeResponse(
              statusCode: 200,
              contentLength: body.length,
              stream: Stream.value(body),
            );
          }
          if (uri.toString() == kAntigravityHubUpdaterReleasesUrl) {
            return _FakeResponse(
              statusCode: 503,
              stream: const Stream<List<int>>.empty(),
            );
          }
          return _FakeResponse(
            statusCode: 200,
            contentLength: 0,
            stream: const Stream<List<int>>.empty(),
          );
        }),
      );

      expect(recorded.any((e) => e.$2 == 'UPDATE_EXEC_IDS'), isTrue,
          reason: 'recorded=$recorded');
      expect(recorded.any((e) => e.$2 == 'UPDATE_SHA256'), isFalse,
          reason: 'recorded=$recorded');
      expect(status.checked, isTrue);
      expect(status.message, contains('503'));
      expect(status.message.toLowerCase(), contains('package'));
    },
  );

  test('UP-18: unsupported linux package kinds are removed', () {
    final names = AppInstallKind.values.map((k) => k.name).toSet();
    expect(names, isNot(contains('linuxDeb')));
    expect(names, isNot(contains('linuxRpm')));
    expect(names, contains('linuxAppImage'));
    expect(names, contains('macosBundle'));
    expect(names, contains('linuxReadOnly'));
    expect(names, contains('linuxPortable'));
  });
}
