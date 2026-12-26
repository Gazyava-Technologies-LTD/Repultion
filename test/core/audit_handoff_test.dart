import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/app_updater.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

class _FakeHeaders implements HttpHeaders {
  final Map<String, String> values = {};

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    values[name.toLowerCase()] = value.toString();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeResponse extends Stream<List<int>> implements HttpClientResponse {
  _FakeResponse({
    required this.statusCode,
    required this._stream,
    this.contentLength = -1,
  });

  @override
  final int statusCode;

  @override
  final int contentLength;

  final Stream<List<int>> _stream;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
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
  _FakeRequest(this._closeHandler);

  @override
  final _FakeHeaders headers = _FakeHeaders();

  @override
  bool followRedirects = true;

  final Future<HttpClientResponse> Function(_FakeHeaders headers) _closeHandler;

  @override
  Future<HttpClientResponse> close() => _closeHandler(headers);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeHttpClient implements HttpClient {
  _FakeHttpClient(this._handler);

  final Future<HttpClientResponse> Function(Uri uri, _FakeHeaders headers)
  _handler;

  @override
  bool autoUncompress = true;

  @override
  Duration? connectionTimeout;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async =>
      _FakeRequest((headers) => _handler(url, headers));

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeProcess implements Process {
  _FakeProcess({Future<int>? exitCode, this.detached = false})
    : _exitCode = exitCode ?? Future<int>.value(0);

  final Future<int> _exitCode;
  final bool detached;
  bool killed = false;

  @override
  Stream<List<int>> get stdout => const Stream<List<int>>.empty();

  @override
  Stream<List<int>> get stderr => const Stream<List<int>>.empty();

  @override
  int get pid => 424242;

  @override
  Future<int> get exitCode {
    if (detached) {
      throw StateError('Bad state: Process is detached');
    }
    return _exitCode;
  }

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    killed = true;
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Map<String, dynamic> _releaseJson({
  required String assetName,
  required int size,
  String tag = 'v0.2.2',
}) => {
  'tag_name': tag,
  'name': 'Repultion $tag',
  'draft': false,
  'prerelease': false,
  'body': 'Release $tag',
  'html_url': 'https://github.com/$kRepultionReleasesRepo/releases/tag/$tag',
  'published_at': '2026-12-20T12:00:00Z',
  'assets': [
    {
      'name': assetName,
      'browser_download_url':
          'https://github.com/$kRepultionReleasesRepo/releases/download/$tag/$assetName',
      'size': size,
    },
    {
      'name': 'SHA256SUMS',
      'browser_download_url':
          'https://github.com/$kRepultionReleasesRepo/releases/download/$tag/SHA256SUMS',
      'size': 256,
    },
  ],
};

HttpClient Function() _releaseHttpClient({
  required String assetName,
  required List<int> payloadBytes,
}) {
  final validSha = sha256Bytes(payloadBytes);
  final sumsBytes = utf8.encode('$validSha  $assetName\n');
  return () => _FakeHttpClient((uri, headers) async {
    if (uri.host == 'api.github.com') {
      final body = utf8.encode(
        jsonEncode([
          _releaseJson(assetName: assetName, size: payloadBytes.length),
        ]),
      );
      return _FakeResponse(
        statusCode: 200,
        contentLength: body.length,
        stream: Stream.value(body),
      );
    }
    if (uri.path.endsWith('SHA256SUMS')) {
      return _FakeResponse(
        statusCode: 200,
        contentLength: sumsBytes.length,
        stream: Stream.value(sumsBytes),
      );
    }
    return _FakeResponse(
      statusCode: 200,
      contentLength: payloadBytes.length,
      stream: Stream.value(payloadBytes),
    );
  });
}

Directory _createTempDir(String prefix) {
  final dir = Directory.systemTemp.createTempSync(prefix);
  addTearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });
  return dir;
}

Future<List<int>> _makeLinuxTarball(Directory tmp) async {
  final srcBundle = await Directory(p.join(tmp.path, 'src_bundle')).create();
  await File(p.join(srcBundle.path, 'repultion')).writeAsString('#!/bin/sh\n');
  final archiveFile = File(p.join(tmp.path, 'fixture.tar.gz'));
  final tarResult = await Process.run('tar', [
    '-czf',
    archiveFile.path,
    '-C',
    srcBundle.path,
    '.',
  ]);
  expect(tarResult.exitCode, 0, reason: 'tar failed: ${tarResult.stderr}');
  return archiveFile.readAsBytes();
}

void main() {
  group('App update handoff safety', () {
    test('failed helper start leaves the core running', () async {
      final tmp = _createTempDir('repultion_handoff_fail_start_');
      const assetName = 'Repultion-windows-x64-setup.exe';
      final payloadBytes = utf8.encode('MZ-setup-bytes');
      var beforeRestartCalls = 0;
      var exitCalls = 0;
      String? launchedExe;

      final ctrl = AppUpdateController(
        currentVersion: '0.2.0',
        operatingSystem: 'windows',
        executablePath: r'C:\Apps\Repultion\repultion.exe',
        environment: const {'SystemRoot': r'D:\Win'},
        installKindDetector: () async => AppInstallKind.windowsInstaller,
        dataDirResolver: () async => tmp,
        tempDirResolver: () async => tmp,
        beforeRestart: () async => beforeRestartCalls++,
        exitProcess: () async => exitCalls++,
        processStarter: (exe, args, {mode = ProcessStartMode.normal}) async {
          launchedExe = exe;
          throw ProcessException(exe, args, 'blocked by AppLocker');
        },
        httpClientFactory: _releaseHttpClient(
          assetName: assetName,
          payloadBytes: payloadBytes,
        ),
      );
      addTearDown(ctrl.dispose);

      await ctrl.checkForUpdates(force: true);
      expect(await ctrl.downloadAndInstall(), isFalse);
      expect(beforeRestartCalls, 0);
      expect(exitCalls, 0);
      expect(ctrl.state.phase, AppUpdatePhase.error);
      expect(
        launchedExe,
        r'D:\Win\System32\WindowsPowerShell\v1.0\powershell.exe',
      );
    });

    test('helper that never writes the marker does not trigger exit', () async {
      final tmp = _createTempDir('repultion_handoff_no_marker_');
      const assetName = 'Repultion-windows-x64-setup.exe';
      final payloadBytes = utf8.encode('MZ-setup-bytes');
      var beforeRestartCalls = 0;
      var exitCalls = 0;
      late _FakeProcess spawned;

      final ctrl = AppUpdateController(
        currentVersion: '0.2.0',
        operatingSystem: 'windows',
        executablePath: r'C:\Apps\Repultion\repultion.exe',
        environment: const {},
        helperStartTimeout: const Duration(milliseconds: 250),
        installKindDetector: () async => AppInstallKind.windowsInstaller,
        dataDirResolver: () async => tmp,
        tempDirResolver: () async => tmp,
        beforeRestart: () async => beforeRestartCalls++,
        exitProcess: () async => exitCalls++,
        processStarter: (exe, args, {mode = ProcessStartMode.normal}) async {
          spawned = _FakeProcess(exitCode: Completer<int>().future);
          return spawned;
        },
        httpClientFactory: _releaseHttpClient(
          assetName: assetName,
          payloadBytes: payloadBytes,
        ),
      );
      addTearDown(ctrl.dispose);

      await ctrl.checkForUpdates(force: true);
      expect(await ctrl.downloadAndInstall(), isFalse);
      expect(beforeRestartCalls, 0);
      expect(exitCalls, 0);
      expect(spawned.killed, isTrue);
      expect(ctrl.state.phase, AppUpdatePhase.error);
      expect(ctrl.state.errorMessage, contains('ExecutionPolicy'));
      expect(ctrl.state.errorMessage, contains('AllSigned'));
    });

    test('failed Linux helper start and missing marker leave the core running', () async {
      final tmp = _createTempDir('repultion_handoff_linux_fail_');
      const assetName = 'Repultion-linux-x64.tar.gz';
      final payloadBytes = await _makeLinuxTarball(tmp);
      var beforeRestartCalls = 0;
      var exitCalls = 0;

      final failStart = AppUpdateController(
        currentVersion: '0.2.0',
        operatingSystem: 'linux',
        executablePath: p.join(tmp.path, 'install', 'repultion'),
        helperStartTimeout: const Duration(milliseconds: 250),
        installKindDetector: () async => AppInstallKind.linuxPortable,
        dataDirResolver: () async => tmp,
        tempDirResolver: () async => tmp,
        beforeRestart: () async => beforeRestartCalls++,
        exitProcess: () async => exitCalls++,
        processStarter: (exe, args, {mode = ProcessStartMode.normal}) async {
          throw ProcessException(exe, args, 'not found');
        },
        httpClientFactory: _releaseHttpClient(
          assetName: assetName,
          payloadBytes: payloadBytes,
        ),
      );
      addTearDown(failStart.dispose);

      await failStart.checkForUpdates(force: true);
      expect(await failStart.downloadAndInstall(), isFalse);
      expect(beforeRestartCalls, 0);
      expect(exitCalls, 0);
      expect(failStart.state.phase, AppUpdatePhase.error);

      late _FakeProcess hung;
      final noMarker = AppUpdateController(
        currentVersion: '0.2.0',
        operatingSystem: 'linux',
        executablePath: p.join(tmp.path, 'install', 'repultion'),
        helperStartTimeout: const Duration(milliseconds: 250),
        installKindDetector: () async => AppInstallKind.linuxPortable,
        dataDirResolver: () async => tmp,
        tempDirResolver: () async => tmp,
        beforeRestart: () async => beforeRestartCalls++,
        exitProcess: () async => exitCalls++,
        processStarter: (exe, args, {mode = ProcessStartMode.normal}) async {
          hung = _FakeProcess(
            exitCode: Completer<int>().future,
            detached: mode == ProcessStartMode.detached,
          );
          return hung;
        },
        httpClientFactory: _releaseHttpClient(
          assetName: assetName,
          payloadBytes: payloadBytes,
        ),
      );
      addTearDown(noMarker.dispose);

      await noMarker.checkForUpdates(force: true);
      expect(await noMarker.downloadAndInstall(), isFalse);
      expect(beforeRestartCalls, 0);
      expect(exitCalls, 0);
      expect(hung.killed, isTrue);
      expect(noMarker.state.phase, AppUpdatePhase.error);
    });

    test('Windows handoff resolves absolute PowerShell path and waits for marker before restart', () async {
      final tmp = _createTempDir('repultion_handoff_win_ok_');
      const assetName = 'Repultion-windows-x64-setup.exe';
      final payloadBytes = utf8.encode('MZ-setup-bytes');
      final events = <String>[];
      String? launchedExe;

      final ctrl = AppUpdateController(
        currentVersion: '0.2.0',
        operatingSystem: 'windows',
        executablePath: r'C:\Apps\Repultion\repultion.exe',
        environment: const {},
        installKindDetector: () async => AppInstallKind.windowsInstaller,
        dataDirResolver: () async => tmp,
        tempDirResolver: () async => tmp,
        beforeRestart: () async => events.add('beforeRestart'),
        exitProcess: () async => events.add('exit'),
        processStarter: (exe, args, {mode = ProcessStartMode.normal}) async {
          launchedExe = exe;
          events.add('start');
          final scriptPath = args[args.indexOf('-File') + 1];
          final marker = File(p.join(p.dirname(scriptPath), 'started'));
          unawaited(
            Future<void>.delayed(const Duration(milliseconds: 20)).then((_) {
              events.add('marker');
              marker.writeAsStringSync('');
            }),
          );
          return _FakeProcess();
        },
        httpClientFactory: _releaseHttpClient(
          assetName: assetName,
          payloadBytes: payloadBytes,
        ),
      );
      addTearDown(ctrl.dispose);

      await ctrl.checkForUpdates(force: true);
      expect(await ctrl.downloadAndInstall(), isTrue);
      expect(
        launchedExe,
        r'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe',
      );
      expect(events, ['start', 'marker', 'beforeRestart', 'exit']);
    });

    test('Linux portable handoff waits for marker before beforeRestart and exit', () async {
      final tmp = _createTempDir('repultion_handoff_linux_ok_');
      const assetName = 'Repultion-linux-x64.tar.gz';
      final payloadBytes = await _makeLinuxTarball(tmp);
      final events = <String>[];

      final ctrl = AppUpdateController(
        currentVersion: '0.2.0',
        operatingSystem: 'linux',
        executablePath: p.join(tmp.path, 'install', 'repultion'),
        installKindDetector: () async => AppInstallKind.linuxPortable,
        dataDirResolver: () async => tmp,
        tempDirResolver: () async => tmp,
        beforeRestart: () async => events.add('beforeRestart'),
        exitProcess: () async => events.add('exit'),
        processStarter: (exe, args, {mode = ProcessStartMode.normal}) async {
          events.add('start');
          final scriptPath = args[1];
          final marker = File(p.join(p.dirname(scriptPath), 'started'));
          unawaited(
            Future<void>.delayed(const Duration(milliseconds: 20)).then((_) {
              events.add('marker');
              marker.writeAsStringSync('');
            }),
          );
          return _FakeProcess(detached: mode == ProcessStartMode.detached);
        },
        httpClientFactory: _releaseHttpClient(
          assetName: assetName,
          payloadBytes: payloadBytes,
        ),
      );
      addTearDown(ctrl.dispose);

      await ctrl.checkForUpdates(force: true);
      expect(await ctrl.downloadAndInstall(), isTrue);
      expect(events, ['start', 'marker', 'beforeRestart', 'exit']);
    });

    test(
      'Windows updater scripts write started marker safely before waiting',
      () {
        final setup = buildWindowsSetupUpdaterScript();
        final setupMarkerIdx = setup.indexOf("FileMode]::CreateNew");
        final setupLogIdx = setup.indexOf('Write-Log');
        expect(setupMarkerIdx, isNonNegative);
        expect(setup, contains('ReparsePoint'));
        expect(setup, contains("'started'"));
        expect(setupMarkerIdx, lessThan(setupLogIdx));
        expect(setup, contains(r'$exitCode = [int]$proc.ExitCode'));

        final portable = buildWindowsPortableUpdaterScript();
        final portableMarkerIdx = portable.indexOf("FileMode]::CreateNew");
        final portableLogIdx = portable.indexOf('Write-Log');
        expect(portableMarkerIdx, isNonNegative);
        expect(portable, contains('ReparsePoint'));
        expect(portable, contains("'started'"));
        expect(portableMarkerIdx, lessThan(portableLogIdx));
        expect(portable, contains(r'$hasValidParent'));
        expect(portable, contains(r'if (-not $ElevatedCopyOnly)'));
      },
    );

    test(
      'Linux helper script writes started marker and refuses pre-existing symlink',
      () async {
        final tmp = _createTempDir('repultion_handoff_sh_marker_');
        final victim = File(p.join(tmp.path, 'victim'))
          ..writeAsStringSync('keep');
        final symlinkDir = Directory(p.join(tmp.path, 'sym_script'))
          ..createSync();
        final symlinkMarker = Link(p.join(symlinkDir.path, 'started'))
          ..createSync(victim.path);
        final symScript = File(p.join(symlinkDir.path, 'apply.sh'))
          ..writeAsStringSync(buildLinuxRelaunchScript());

        final symRes = await Process.run('sh', [
          symScript.path,
          '999999999',
          p.join(tmp.path, 'missing_exe'),
        ]).timeout(const Duration(seconds: 15));
        expect(symRes.exitCode, isNot(0));
        expect(
          FileSystemEntity.typeSync(symlinkMarker.path, followLinks: false),
          FileSystemEntityType.link,
        );
        expect(victim.readAsStringSync(), 'keep');

        final liveDir = Directory(p.join(tmp.path, 'live_script'))
          ..createSync();
        final liveScript = File(p.join(liveDir.path, 'apply.sh'))
          ..writeAsStringSync(buildLinuxRelaunchScript());
        final markerPath = p.join(liveDir.path, 'started');
        final sleeper = await Process.start('sleep', ['30']);
        addTearDown(() => sleeper.kill());
        final helper = await Process.start('sh', [
          liveScript.path,
          '${sleeper.pid}',
          p.join(tmp.path, 'missing_exe'),
        ]);
        addTearDown(() => helper.kill());

        final deadline = DateTime.now().add(const Duration(seconds: 10));
        var sawMarker = false;
        while (DateTime.now().isBefore(deadline)) {
          if (FileSystemEntity.typeSync(markerPath, followLinks: false) ==
              FileSystemEntityType.file) {
            sawMarker = true;
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
        expect(sawMarker, isTrue);
        sleeper.kill();
        expect(
          await helper.exitCode.timeout(const Duration(seconds: 10)),
          0,
        );
      },
      testOn: 'linux',
      tags: const ['system'],
    );

    test(
      'real detached Process.start Linux handoff writes started marker without StateError',
      () async {
        List<int> findHelperPids(String scriptPath) {
          final found = <int>[];
          for (final entry in Directory('/proc').listSync(followLinks: false)) {
            final name = p.basename(entry.path);
            final entryPid = int.tryParse(name);
            if (entryPid == null || entryPid == pid) continue;
            try {
              final cmdline = File(
                p.join(entry.path, 'cmdline'),
              ).readAsBytesSync();
              if (cmdline.isEmpty) continue;
              final args = utf8.decode(cmdline, allowMalformed: true).split('\x00');
              if (args.contains(scriptPath)) {
                found.add(entryPid);
              }
            } on FileSystemException {
              continue;
            }
          }
          return found;
        }

        void killHelperProcesses(String scriptPath) {
          for (final helperPid in findHelperPids(scriptPath)) {
            var killedGroup = false;
            try {
              final stat = File('/proc/$helperPid/stat').readAsStringSync();
              final rparen = stat.lastIndexOf(')');
              if (rparen != -1) {
                final fields = stat.substring(rparen + 2).split(' ');
                if (fields.length > 2) {
                  final pgrp = int.tryParse(fields[2]);
                  if (pgrp == helperPid && helperPid != pid) {
                    killedGroup = Process.killPid(
                      -helperPid,
                      ProcessSignal.sigkill,
                    );
                  }
                }
              }
            } on FileSystemException {
              continue;
            }
            if (!killedGroup) {
              Process.killPid(helperPid, ProcessSignal.sigkill);
            }
          }
        }

        final tmp = _createTempDir('repultion_handoff_real_detached_');
        const assetName = 'Repultion-linux-x64.tar.gz';
        final payloadBytes = await _makeLinuxTarball(tmp);
        final events = <String>[];
        String? scriptPath;
        Process? startedProc;
        var markerExistedBeforeRestart = false;

        addTearDown(() async {
          if (scriptPath != null) {
            killHelperProcesses(scriptPath!);
            final deadline = DateTime.now().add(const Duration(seconds: 5));
            while (DateTime.now().isBefore(deadline) &&
                findHelperPids(scriptPath!).isNotEmpty) {
              await Future<void>.delayed(const Duration(milliseconds: 25));
            }
            expect(findHelperPids(scriptPath!), isEmpty);
          }
          startedProc?.kill(ProcessSignal.sigkill);
        });

        final ctrl = AppUpdateController(
          currentVersion: '0.2.0',
          operatingSystem: 'linux',
          executablePath: p.join(tmp.path, 'install', 'repultion'),
          helperStartTimeout: const Duration(seconds: 10),
          installKindDetector: () async => AppInstallKind.linuxPortable,
          dataDirResolver: () async => tmp,
          tempDirResolver: () async => tmp,
          processStarter: (exe, args, {mode = ProcessStartMode.normal}) async {
            expect(mode, ProcessStartMode.detached);
            scriptPath = exe == 'setsid' ? args[1] : args[0];
            events.add('start');
            final proc = await Process.start(exe, args, mode: mode);
            startedProc = proc;
            return proc;
          },
          beforeRestart: () async {
            expect(scriptPath, isNotNull);
            markerExistedBeforeRestart =
                FileSystemEntity.typeSync(
                  p.join(p.dirname(scriptPath!), 'started'),
                  followLinks: false,
                ) ==
                FileSystemEntityType.file;
            events.add('beforeRestart');
          },
          exitProcess: () async {
            events.add('exit');
          },
          httpClientFactory: _releaseHttpClient(
            assetName: assetName,
            payloadBytes: payloadBytes,
          ),
        );
        addTearDown(ctrl.dispose);

        await ctrl.checkForUpdates(force: true);
        final ok = await ctrl.downloadAndInstall();
        expect(
          ok,
          isTrue,
          reason:
              'phase=${ctrl.state.phase} error=${ctrl.state.errorMessage}',
        );
        expect(markerExistedBeforeRestart, isTrue);
        expect(events, ['start', 'beforeRestart', 'exit']);
        expect(ctrl.state.errorMessage, isNull);
      },
      testOn: 'linux',
      tags: const ['system'],
    );
  });
}
