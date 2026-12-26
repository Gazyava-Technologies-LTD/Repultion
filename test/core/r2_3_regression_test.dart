import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/app_updater.dart';
import 'package:agy_client/core/diag_reporter.dart';
import 'package:agy_client/core/models/parsing.dart';
import 'package:agy_client/core/models/project.dart';
import 'package:agy_client/core/services/android_sidecar.dart';
import 'package:agy_client/core/services/desktop.dart';
import 'package:agy_client/core/updates/installer.dart';
import 'package:agy_client/core/updates/verification.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

class _TrackingStream extends Stream<List<int>> {
  int listenCount = 0;
  int cancelCount = 0;
  final _controller = StreamController<List<int>>();

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    listenCount++;
    final sub = _controller.stream.listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
    return _TrackingSubscription(sub, () => cancelCount++);
  }

  Future<void> close() => _controller.close();
}

class _TrackingSubscription<T> implements StreamSubscription<T> {
  _TrackingSubscription(this._inner, this._onCancel);

  final StreamSubscription<T> _inner;
  final void Function() _onCancel;
  bool _cancelled = false;

  @override
  Future<void> cancel() {
    if (!_cancelled) {
      _cancelled = true;
      _onCancel();
    }
    return _inner.cancel();
  }

  @override
  Future<E> asFuture<E>([E? futureValue]) => _inner.asFuture<E>(futureValue);

  @override
  bool get isPaused => _inner.isPaused;

  @override
  void onData(void Function(T data)? handleData) => _inner.onData(handleData);

  @override
  void onDone(void Function()? handleDone) => _inner.onDone(handleDone);

  @override
  void onError(Function? handleError) => _inner.onError(handleError);

  @override
  void pause([Future<void>? resumeSignal]) => _inner.pause(resumeSignal);

  @override
  void resume() => _inner.resume();
}

class _TrackingProcess implements Process {
  _TrackingProcess({
    required this.stdoutStream,
    required this.stderrStream,
  });

  final _TrackingStream stdoutStream;
  final _TrackingStream stderrStream;
  final exitCompleter = Completer<int>();
  bool killed = false;

  @override
  Stream<List<int>> get stdout => stdoutStream;

  @override
  Stream<List<int>> get stderr => stderrStream;

  @override
  Future<int> get exitCode => exitCompleter.future;

  @override
  IOSink get stdin => throw UnimplementedError();

  @override
  int get pid => 12345;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    killed = true;
    return true;
  }
}

List<int> _encodeUtf16Le(String value, {bool bom = false}) {
  final out = <int>[if (bom) ...[0xFF, 0xFE]];
  for (final unit in value.codeUnits) {
    out.add(unit & 0xFF);
    out.add((unit >> 8) & 0xFF);
  }
  return out;
}

void main() {
  test('R2-3-1: ProjectItem.fromJson drops Windows drive-relative paths', () {
    final item = ProjectItem.fromJson({
      'id': 'proj-1',
      'name': 'Demo',
      'projectResources': {
        'resources': [
          {'workspacePath': r'C:relative\proj'},
          {'workspacePath': 'd:foo'},
          {'workspacePath': 'C:'},
          {'workspaceUri': 'file:///home/user/repo'},
          {'workspacePath': '/home/user/other'},
        ],
      },
    });
    expect(item.workspaceUris, [
      'file:///home/user/repo',
      Uri.file('/home/user/other').toString(),
    ]);
  });

  test(
    'R2-1-5: isInternalAntigravityPath handles file:// without third slash and multi-encoded escapes',
    () {
      expect(isInternalAntigravityPath('file://swarm/swarm_board'), isTrue);
      expect(
        isInternalAntigravityPath('file://android-cli-plugin/device-hub'),
        isTrue,
      );
      expect(
        isInternalAntigravityPath('file://.gemini/antigravity/brain/abc'),
        isTrue,
      );
      expect(
        isInternalAntigravityPath('file://host/.gemini/antigravity/brain/abc'),
        isTrue,
      );
      expect(
        isInternalAntigravityPath('file:///%252egemini/antigravity/brain/abc'),
        isTrue,
      );
      expect(
        isInternalAntigravityPath(
          'file:///%25252egemini/antigravity/scratch/tmp',
        ),
        isTrue,
      );
      expect(isInternalAntigravityPath('file://host/safe/workspace'), isFalse);
      expect(isInternalAntigravityPath('file:///home/user/project'), isFalse);
    },
  );

  test(
    'R2-3-2: Windows executable and batch checks strip NTFS alternate data streams',
    () {
      expect(
        isExecutableFilePath(r'C:\tmp\evil.exe::$DATA', isWindows: true),
        isTrue,
      );
      expect(
        isExecutableFilePath(r'C:\tmp\evil.exe:foo.txt:$DATA', isWindows: true),
        isTrue,
      );
      expect(
        isExecutableFilePath('C:evil.exe', isWindows: true),
        isTrue,
      );
      expect(
        isExecutableFilePath(r'C:evil.exe::$DATA', isWindows: true),
        isTrue,
      );
      expect(
        isExecutableFilePath(r'C:\tmp\evil.bat:stream', isWindows: true),
        isTrue,
      );
      expect(
        isExecutableFilePath(r'C:\tmp\evil.bat. :$DATA', isWindows: true),
        isTrue,
      );
      expect(
        isExecutableFilePath(r'C:\tmp\readme.txt:evil.exe', isWindows: true),
        isFalse,
      );
      expect(
        isExecutableFilePath(r'C:\dir:stream\file.txt', isWindows: true),
        isFalse,
      );
      expect(
        isExecutableFilePath(r'/tmp/evil.sh:stream', isWindows: false),
        isFalse,
      );

      expect(isWindowsBatchScript('C:evil.bat'), isTrue);
      expect(isWindowsBatchScript(r'C:\tools\android.bat::$DATA'), isTrue);
      expect(isWindowsBatchScript(r'C:\tools\android.cmd:stream'), isTrue);
      expect(isWindowsBatchScript(r'C:\tools\android.bat. :$DATA'), isTrue);
      expect(isWindowsBatchScript(r'C:\tools\my:dir\adb.exe'), isFalse);
      expect(isWindowsBatchScript(r'C:\dir:stream\file.txt'), isFalse);
    },
  );

  test(
    'R2-3-3: decodeWslListOutput decodes UTF-16LE with BOM, Cyrillic, and odd trailing byte',
    () {
      expect(decodeWslListOutput(const []), '');
      expect(decodeWslListOutput(const [0x41]), '');
      expect(decodeWslListOutput(const [0xFF, 0xFE]), '');
      expect(
        decodeWslListOutput(_encodeUtf16Le('Ubuntu\r\nДебиан-24\r\n', bom: true)),
        'Ubuntu\r\nДебиан-24\r\n',
      );
      expect(
        decodeWslListOutput([
          ..._encodeUtf16Le('Тест', bom: false),
          0x42, // dangling odd byte must be ignored
        ]),
        'Тест',
      );
    },
  );

  test(
    'R2-5-3: ProcessRunner.run cancels raw stdout/stderr pipes on early stop',
    () async {
      final stdoutStream = _TrackingStream();
      final stderrStream = _TrackingStream();
      final proc = _TrackingProcess(
        stdoutStream: stdoutStream,
        stderrStream: stderrStream,
      );
      addTearDown(() async {
        await stdoutStream.close();
        await stderrStream.close();
      });

      var cancelNow = false;
      final runner = ProcessRunner(
        startProcess: (
          executable,
          arguments, {
          workingDirectory,
          environment,
          mode = ProcessStartMode.normal,
          runInShell = false,
        }) async {
          // Flip cancellation right after process spawns, before iterators start.
          cancelNow = true;
          return proc;
        },
      );

      final result = await runner.run(
        'fake-cmd',
        const [],
        isCancelled: () => cancelNow,
      );

      expect(result.cancelled, isTrue);
      expect(proc.killed, isTrue);
      expect(stdoutStream.listenCount, 1);
      expect(stdoutStream.cancelCount, 1);
      expect(stderrStream.listenCount, 1);
      expect(stderrStream.cancelCount, 1);
    },
  );

  test(
    'R2-5-3: ProcessRunner.run cancels started iterators on timeout',
    () async {
      final stdoutStream = _TrackingStream();
      final stderrStream = _TrackingStream();
      final proc = _TrackingProcess(
        stdoutStream: stdoutStream,
        stderrStream: stderrStream,
      );
      addTearDown(() async {
        await stdoutStream.close();
        await stderrStream.close();
      });

      final runner = ProcessRunner(
        startProcess: (
          executable,
          arguments, {
          workingDirectory,
          environment,
          mode = ProcessStartMode.normal,
          runInShell = false,
        }) async => proc,
      );

      final result = await runner.run(
        'slow-cmd',
        const [],
        timeout: const Duration(milliseconds: 30),
      );

      expect(result.timedOut, isTrue);
      expect(proc.killed, isTrue);
      expect(stdoutStream.cancelCount, 1);
      expect(stderrStream.cancelCount, 1);
    },
  );

  test(
    'R2-3-5: windowsSevenZipCandidates accepts only local drive-letter directories',
    () {
      final candidates = windowsSevenZipCandidates(
        pathContext: p.windows,
        environment: const {
          'ProgramFiles': r'\\server\share\Program Files',
          'ProgramW6432': r'\\.\C:\Program Files',
          'ProgramFiles(x86)': r'\\?\C:\Program Files (x86)',
          'LOCALAPPDATA': r'\\?\UNC\server\share\local',
          'PATH': r'\\evil\bin;\\.\pipe;\\?\D:\tools;D:\tools\7z;c:/bin',
        },
      );
      expect(candidates, [
        r'C:\Program Files\7-Zip\7z.exe',
        r'C:\Program Files (x86)\7-Zip\7z.exe',
        r'D:\tools\7z\7z.exe',
        r'c:\bin\7z.exe',
      ]);
    },
  );

  test(
    'R2-3-9, R2-3-10, R2-1-7: parsing and desktop path hardening',
    () {
      expect(pathToFileUri('FILE:///etc/hosts'), 'FILE:///etc/hosts');
      expect(pathToFileUri('File:///C:/work/a.txt'), 'File:///C:/work/a.txt');

      expect(fileUriToPath('file:relative.png', windows: false), isEmpty);
      expect(fileUriToPath('file:./relative.png', windows: false), isEmpty);
      expect(fileUriToPath('file://', windows: false), isEmpty);
      expect(fileUriToPath('file://localhost', windows: false), isEmpty);
      expect(fileUriToPath('file:///tmp/a.png', windows: false), '/tmp/a.png');

      expect(fileUriToPath(r'C:\tmp\CON\a.png', windows: true), isEmpty);
      expect(
        fileUriToPath('file:///C:/tmp/NUL.txt/a.png', windows: true),
        isEmpty,
      );
      expect(
        fileUriToPath(r'C:\tmp\COM1:stream\a.png', windows: true),
        isEmpty,
      );
      expect(
        fileUriToPath(r'C:\tmp\console\a.png', windows: true),
        r'C:\tmp\console\a.png',
      );

      final rootRelOpen = buildExternalFileOpenCommand(
        r'\foo\bar.txt',
        isWindows: true,
        isMacOS: false,
      );
      expect(rootRelOpen, isNotNull);
      expect(
        rootRelOpen!.arguments.single,
        p.windows.normalize(p.windows.absolute(r'\foo\bar.txt')),
      );

      final rootRelReveal = buildRevealInFileManagerCommand(
        r'\foo\bar.txt',
        isWindows: true,
        isMacOS: false,
      );
      expect(rootRelReveal, isNotNull);
      expect(
        rootRelReveal!.arguments.single,
        '/select,${p.windows.normalize(p.windows.absolute(r'\foo\bar.txt'))}',
      );
    },
  );

  test(
    'R2-3-13: isSameWindowsInstallDir strips quotes and extended-length prefix',
    () {
      expect(
        isSameWindowsInstallDir(
          r'"\\?\C:\Program Files\Repultion\"',
          r'c:/Program Files/Repultion',
        ),
        isTrue,
      );
      expect(
        isSameWindowsInstallDir(
          r'\\?\UNC\server\share\Repultion\',
          r'\\server\share\repultion',
        ),
        isTrue,
      );
      expect(isSameWindowsInstallDir('""', r'C:\Repultion'), isFalse);
      expect(isSameWindowsInstallDir(r'""', r'""'), isFalse);
    },
  );

  test(
    'R2-1-8: verifyLanguageServerSignature rejects duplicate or multi-valued O= RDNs',
    () async {
      Future<void> verify(String subject) => verifyLanguageServerSignature(
        r'C:\app\language_server.exe',
        operatingSystem: 'windows',
        runCommand: (executable, args, {environment}) async => ProcessResult(
          0,
          0,
          jsonEncode({'status': 'Valid', 'subject': subject}),
          '',
        ),
      );

      await verify('CN=Google LLC, O=Google LLC, C=US');
      await verify('CN=A+B, O="Google LLC", C=US');

      for (final badSubject in [
        'CN=Evil, O=Google LLC+O=Evil',
        'CN=Evil+O=Google LLC, C=US',
        'O=Google LLC+CN=Evil, C=US',
        'O=Google LLC, O=Other Corp',
        'O=Google LLC, O=Google LLC',
        'O=Google LLC, o=Other Corp',
      ]) {
        await expectLater(
          verify(badSubject),
          throwsA(isFormatException),
          reason: 'Expected rejection for subject: $badSubject',
        );
      }
    },
  );

  test(
    'R2-5-7: _writePersistedState deletes temp file in finally when write fallback throws',
    () async {
      final dir = Directory.systemTemp.createTempSync('r2_5_7_state_');
      addTearDown(() {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });
      // Place a directory at the state file path so rename and direct fallback both fail.
      Directory(p.join(dir.path, 'app_update_state.json')).createSync();

      final logs = <String>[];
      void sink(String level, String tag, String msg) {
        logs.add('$tag:$msg');
      }

      registerDiagLogSink(sink);
      addTearDown(() => unregisterDiagLogSink(sink));

      final controller = AppUpdateController(
        currentVersion: '0.2.9',
        operatingSystem: 'linux',
        dataDirResolver: () async => dir,
      );
      addTearDown(controller.dispose);

      await controller.skipVersion('0.2.10');

      final leftovers = dir
          .listSync()
          .where((e) => p.basename(e.path).contains('.tmp.'))
          .toList();
      expect(leftovers, isEmpty);
      expect(logs.any((l) => l.startsWith('APP_UPDATER_SAVE:')), isTrue);
    },
  );
}
