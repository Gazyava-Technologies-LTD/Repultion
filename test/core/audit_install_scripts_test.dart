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

Map<String, dynamic> _appImageReleaseJson({
  required String tag,
  required String assetName,
  required int size,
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
      'size': 128,
    },
  ],
};

Directory _createTempDir(String prefix) {
  final dir = Directory.systemTemp.createTempSync(prefix);
  addTearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });
  return dir;
}

void _chmod(String path, String mode) {
  final res = Process.runSync('chmod', [mode, path]);
  if (res.exitCode != 0) {
    fail('chmod $mode $path failed: ${res.stderr}');
  }
}

void main() {
  group('Linux shell updater scripts', () {
    test(
      'apply script copies files even when the shared log is not writable',
      () async {
        final tmp = _createTempDir('repultion_audit_log_');
        final src = Directory(p.join(tmp.path, 'src'))..createSync();
        final dst = Directory(p.join(tmp.path, 'dst'))..createSync();
        final staging = Directory(p.join(tmp.path, 'staging'))..createSync();
        final download = Directory(p.join(tmp.path, 'download'))..createSync();
        final data = Directory(p.join(tmp.path, 'data'))..createSync();
        final home = Directory(p.join(tmp.path, 'home'))..createSync();
        final sharedTmp = Directory(p.join(tmp.path, 'shared_tmp'))
          ..createSync();
        final stateDir = Directory(
          p.join(tmp.path, 'xdg_state', 'repultion'),
        )..createSync(recursive: true);
        final scriptDir = Directory(p.join(tmp.path, 'script'))..createSync();

        final sharedLog = File(
          p.join(sharedTmp.path, 'repultion_ota_update.log'),
        )..writeAsStringSync('locked\n');
        _chmod(sharedLog.path, '0444');

        final stateLog = File(
          p.join(stateDir.path, 'repultion_ota_update.log'),
        )..writeAsStringSync('locked\n');
        _chmod(stateLog.path, '0444');

        File(p.join(dst.path, 'repultion')).writeAsStringSync('old-bin');
        File(p.join(dst.path, 'stale.txt')).writeAsStringSync('stale');
        File(p.join(src.path, 'repultion')).writeAsStringSync('new-bin');
        File(p.join(src.path, 'extra.txt')).writeAsStringSync('new-extra');

        final scriptFile = File(p.join(scriptDir.path, 'apply.sh'))
          ..writeAsStringSync(buildLinuxPortableUpdaterScript());
        final resultFile = File(p.join(data.path, 'last_update_result.json'));

        final res = await Process.run(
          'sh',
          [
            scriptFile.path,
            '999999999',
            src.path,
            dst.path,
            p.join(dst.path, 'nonexistent_relaunch_target'),
            staging.path,
            download.path,
            resultFile.path,
            '0.3.0',
          ],
          includeParentEnvironment: false,
          environment: {
            'PATH': '/usr/bin:/bin',
            'HOME': home.path,
            'TMPDIR': sharedTmp.path,
            'XDG_STATE_HOME': p.join(tmp.path, 'xdg_state'),
          },
        ).timeout(const Duration(seconds: 20));

        expect(res.exitCode, 0, reason: 'stderr=${res.stderr}');
        expect(File(p.join(dst.path, 'repultion')).readAsStringSync(), 'new-bin');
        expect(File(p.join(dst.path, 'extra.txt')).readAsStringSync(), 'new-extra');
        expect(File(p.join(dst.path, 'stale.txt')).existsSync(), isFalse);

        expect(resultFile.existsSync(), isTrue);
        final decoded =
            jsonDecode(resultFile.readAsStringSync()) as Map<String, dynamic>;
        expect(decoded['ok'], isTrue);
        expect(decoded['code'], 0);
        expect(decoded['version'], '0.3.0');
        expect(decoded['message'], isA<String>());
      },
      testOn: 'linux',
    );

    test(
      'failed copy writes failure result and keeps old bundle',
      () async {
        final tmp = _createTempDir('repultion_audit_fail_cp_');
        final fakeBin = Directory(p.join(tmp.path, 'fake_bin'))..createSync();
        final src = Directory(p.join(tmp.path, 'src'))..createSync();
        final dst = Directory(p.join(tmp.path, 'dst'))..createSync();
        final staging = Directory(p.join(tmp.path, 'staging'))..createSync();
        final download = Directory(p.join(tmp.path, 'download'))..createSync();
        final data = Directory(p.join(tmp.path, 'dir"with\\quote'))
          ..createSync();
        final home = Directory(p.join(tmp.path, 'home'))..createSync();
        final scriptDir = Directory(p.join(tmp.path, 'script'))..createSync();

        // Simulate cp writing partial content into the destination before failing.
        final fakeCp = File(p.join(fakeBin.path, 'cp'))
          ..writeAsStringSync(r'''#!/bin/sh
for last; do :; done
printf 'partial' >"$last/partial.bin" 2>/dev/null || true
echo "cp failed midway" >&2
exit 17
''');
        _chmod(fakeCp.path, '0755');

        File(p.join(dst.path, 'repultion')).writeAsStringSync('old-bin');
        File(p.join(dst.path, 'keep.txt')).writeAsStringSync('keep');
        File(p.join(src.path, 'repultion')).writeAsStringSync('new-bin');
        File(p.join(src.path, 'extra.txt')).writeAsStringSync('new-extra');

        final scriptFile = File(p.join(scriptDir.path, 'apply.sh'))
          ..writeAsStringSync(buildLinuxPortableUpdaterScript());
        final resultFile = File(p.join(data.path, 'last_update_result.json'));

        final res = await Process.run(
          'sh',
          [
            scriptFile.path,
            '999999999',
            src.path,
            dst.path,
            p.join(dst.path, 'nonexistent_relaunch_target'),
            staging.path,
            download.path,
            resultFile.path,
            '0.3"0\\rc1',
          ],
          includeParentEnvironment: false,
          environment: {
            'PATH': '${fakeBin.path}:/usr/bin:/bin',
            'HOME': home.path,
            'XDG_STATE_HOME': p.join(tmp.path, 'state'),
          },
        ).timeout(const Duration(seconds: 20));

        expect(res.exitCode, 0, reason: 'stderr=${res.stderr}');
        expect(File(p.join(dst.path, 'repultion')).readAsStringSync(), 'old-bin');
        expect(File(p.join(dst.path, 'keep.txt')).readAsStringSync(), 'keep');
        expect(File(p.join(dst.path, 'extra.txt')).existsSync(), isFalse);
        expect(File(p.join(dst.path, 'partial.bin')).existsSync(), isFalse);

        final leftoverStages = tmp
            .listSync()
            .where((e) => p.basename(e.path).startsWith('.repultion_ota_'))
            .toList();
        expect(leftoverStages, isEmpty);

        expect(resultFile.existsSync(), isTrue);
        final decoded =
            jsonDecode(resultFile.readAsStringSync()) as Map<String, dynamic>;
        expect(decoded['ok'], isFalse);
        expect(decoded['code'], 17);
        expect(decoded['version'], '0.3"0\\rc1');
        expect((decoded['message'] as String), isNotEmpty);
      },
      testOn: 'linux',
    );
    test(
      'rollback restores old bundle when promoting staged dir fails',
      () async {
        final tmp = _createTempDir('repultion_audit_mv_rollback_');
        final fakeBin = Directory(p.join(tmp.path, 'fake_bin'))..createSync();
        final src = Directory(p.join(tmp.path, 'src'))..createSync();
        final dst = Directory(p.join(tmp.path, 'dst'))..createSync();
        final staging = Directory(p.join(tmp.path, 'staging'))..createSync();
        final download = Directory(p.join(tmp.path, 'download'))..createSync();
        final data = Directory(p.join(tmp.path, 'data'))..createSync();
        final home = Directory(p.join(tmp.path, 'home'))..createSync();
        final scriptDir = Directory(p.join(tmp.path, 'script'))..createSync();
        final counterFile = File(p.join(tmp.path, 'mv_count'));

        final fakeMv = File(p.join(fakeBin.path, 'mv'))
          ..writeAsStringSync('''#!/bin/sh
# Only intercept directory swap calls (skip write_result tmp rename).
case "\$*" in
  *"last_update_result.json"*) exec /bin/mv "\$@" ;;
esac
n=0
[ -f "${counterFile.path}" ] && n="\$(cat "${counterFile.path}")"
n=\$((n + 1))
printf '%s' "\$n" >"${counterFile.path}"
if [ "\$n" -eq 2 ]; then
  echo "simulated promote failure" >&2
  exit 19
fi
exec /bin/mv "\$@"
''');
        _chmod(fakeMv.path, '0755');

        File(p.join(dst.path, 'repultion')).writeAsStringSync('old-bin');
        File(p.join(src.path, 'repultion')).writeAsStringSync('new-bin');

        final scriptFile = File(p.join(scriptDir.path, 'apply.sh'))
          ..writeAsStringSync(buildLinuxPortableUpdaterScript());
        final resultFile = File(p.join(data.path, 'last_update_result.json'));

        final res = await Process.run(
          'sh',
          [
            scriptFile.path,
            '999999999',
            src.path,
            dst.path,
            p.join(dst.path, 'nonexistent_relaunch_target'),
            staging.path,
            download.path,
            resultFile.path,
            '0.3.1',
          ],
          includeParentEnvironment: false,
          environment: {
            'PATH': '${fakeBin.path}:/usr/bin:/bin',
            'HOME': home.path,
            'XDG_STATE_HOME': p.join(tmp.path, 'state'),
          },
        ).timeout(const Duration(seconds: 20));

        expect(res.exitCode, 0, reason: 'stderr=${res.stderr}');
        expect(File(p.join(dst.path, 'repultion')).readAsStringSync(), 'old-bin');
        final leftoverStages = tmp
            .listSync()
            .where((e) => p.basename(e.path).startsWith('.repultion_ota_'))
            .toList();
        expect(leftoverStages, isEmpty);

        final decoded =
            jsonDecode(resultFile.readAsStringSync()) as Map<String, dynamic>;
        expect(decoded['ok'], isFalse);
        expect(decoded['code'], 19);
        expect(decoded['message'], contains('rolled back'));
      },
      testOn: 'linux',
    );

    test(
      'keeps backup directory when both promote and rollback mv fail',
      () async {
        final tmp = _createTempDir('repultion_audit_mv_keep_');
        final fakeBin = Directory(p.join(tmp.path, 'fake_bin'))..createSync();
        final src = Directory(p.join(tmp.path, 'src'))..createSync();
        final dst = Directory(p.join(tmp.path, 'dst'))..createSync();
        final staging = Directory(p.join(tmp.path, 'staging'))..createSync();
        final download = Directory(p.join(tmp.path, 'download'))..createSync();
        final data = Directory(p.join(tmp.path, 'data'))..createSync();
        final home = Directory(p.join(tmp.path, 'home'))..createSync();
        final scriptDir = Directory(p.join(tmp.path, 'script'))..createSync();
        final counterFile = File(p.join(tmp.path, 'mv_count'));

        final fakeMv = File(p.join(fakeBin.path, 'mv'))
          ..writeAsStringSync('''#!/bin/sh
case "\$*" in
  *"last_update_result.json"*) exec /bin/mv "\$@" ;;
esac
n=0
[ -f "${counterFile.path}" ] && n="\$(cat "${counterFile.path}")"
n=\$((n + 1))
printf '%s' "\$n" >"${counterFile.path}"
if [ "\$n" -eq 2 ]; then
  exit 21
fi
if [ "\$n" -eq 3 ]; then
  exit 22
fi
exec /bin/mv "\$@"
''');
        _chmod(fakeMv.path, '0755');

        File(p.join(dst.path, 'repultion')).writeAsStringSync('old-bin');
        File(p.join(src.path, 'repultion')).writeAsStringSync('new-bin');

        final scriptFile = File(p.join(scriptDir.path, 'apply.sh'))
          ..writeAsStringSync(buildLinuxPortableUpdaterScript());
        final resultFile = File(p.join(data.path, 'last_update_result.json'));

        final res = await Process.run(
          'sh',
          [
            scriptFile.path,
            '999999999',
            src.path,
            dst.path,
            p.join(dst.path, 'nonexistent_relaunch_target'),
            staging.path,
            download.path,
            resultFile.path,
            '0.3.2',
          ],
          includeParentEnvironment: false,
          environment: {
            'PATH': '${fakeBin.path}:/usr/bin:/bin',
            'HOME': home.path,
            'XDG_STATE_HOME': p.join(tmp.path, 'state'),
          },
        ).timeout(const Duration(seconds: 20));

        expect(res.exitCode, 0, reason: 'stderr=${res.stderr}');
        final decoded =
            jsonDecode(resultFile.readAsStringSync()) as Map<String, dynamic>;
        expect(decoded['ok'], isFalse);
        expect(decoded['code'], 21);
        final msg = decoded['message'] as String;
        expect(msg, contains('rollback failed'));

        final match = RegExp(r'backup at ([^)]+)\)').firstMatch(msg);
        expect(match, isNotNull, reason: 'msg=$msg');
        final backupPath = match!.group(1)!;
        expect(Directory(backupPath).existsSync(), isTrue);
        expect(
          File(p.join(backupPath, 'repultion')).readAsStringSync(),
          'old-bin',
        );
      },
      testOn: 'linux',
    );

    test(
      'json_escape handles control characters, newlines, tabs, quotes, and backslashes',
      () async {
        final tmp = _createTempDir('repultion_audit_json_escape_');
        final data = Directory(p.join(tmp.path, 'data'))..createSync();
        final scriptDir = Directory(p.join(tmp.path, 'script'))..createSync();
        final home = Directory(p.join(tmp.path, 'home'))..createSync();
        final resultFile = File(p.join(data.path, 'last_update_result.json'));

        final controlChars = List<int>.generate(31, (i) => i + 1);
        final payload =
            'v1"${String.fromCharCodes(controlChars)}\\end';

        final scriptFile = File(p.join(scriptDir.path, 'apply.sh'))
          ..writeAsStringSync(buildLinuxPortableUpdaterScript());

        final res = await Process.run(
          'sh',
          [
            scriptFile.path,
            '999999999',
            p.join(tmp.path, 'missing_src'),
            '//',
            p.join(tmp.path, 'nonexistent_relaunch_target'),
            p.join(tmp.path, 'missing_staging'),
            p.join(tmp.path, 'missing_download'),
            resultFile.path,
            payload,
          ],
          includeParentEnvironment: false,
          environment: {
            'PATH': '/usr/bin:/bin',
            'HOME': home.path,
            'XDG_STATE_HOME': p.join(tmp.path, 'state'),
          },
        ).timeout(const Duration(seconds: 20));

        expect(res.exitCode, 0, reason: 'stderr=${res.stderr}');
        final decoded =
            jsonDecode(resultFile.readAsStringSync()) as Map<String, dynamic>;
        expect(decoded['ok'], isFalse);
        expect(decoded['message'], 'Refusing to replace root directory');
        expect(decoded['version'], payload);
      },
      testOn: 'linux',
    );

    test(
      'apply script ignores symlink LOG_DIR and relative HOME',
      () async {
        final tmp = _createTempDir('repultion_audit_log_symlink_');
        final src = Directory(p.join(tmp.path, 'src'))..createSync();
        final dst = Directory(p.join(tmp.path, 'dst'))..createSync();
        final staging = Directory(p.join(tmp.path, 'staging'))..createSync();
        final download = Directory(p.join(tmp.path, 'download'))..createSync();
        final data = Directory(p.join(tmp.path, 'data'))..createSync();
        final scriptDir = Directory(p.join(tmp.path, 'script'))..createSync();
        final stateRoot = Directory(p.join(tmp.path, 'xdg_state'))
          ..createSync();
        final targetDir = Directory(p.join(tmp.path, 'outside_log_target'))
          ..createSync();
        Link(p.join(stateRoot.path, 'repultion'))
            .createSync(targetDir.path);

        File(p.join(dst.path, 'repultion')).writeAsStringSync('old');
        File(p.join(src.path, 'repultion')).writeAsStringSync('new');

        final scriptFile = File(p.join(scriptDir.path, 'apply.sh'))
          ..writeAsStringSync(buildLinuxPortableUpdaterScript());
        final resultFile = File(p.join(data.path, 'last_update_result.json'));

        final res = await Process.run(
          'sh',
          [
            scriptFile.path,
            '999999999',
            src.path,
            dst.path,
            p.join(dst.path, 'nonexistent_relaunch_target'),
            staging.path,
            download.path,
            resultFile.path,
            '0.3.3',
          ],
          includeParentEnvironment: false,
          environment: {
            'PATH': '/usr/bin:/bin',
            'HOME': 'relative/home',
            'XDG_STATE_HOME': stateRoot.path,
          },
        ).timeout(const Duration(seconds: 20));

        expect(res.exitCode, 0, reason: 'stderr=${res.stderr}');
        expect(File(p.join(dst.path, 'repultion')).readAsStringSync(), 'new');
        expect(targetDir.listSync(), isEmpty);
        final decoded =
            jsonDecode(resultFile.readAsStringSync()) as Map<String, dynamic>;
        expect(decoded['ok'], isTrue);
      },
      testOn: 'linux',
    );

    test(
      'AppImage script replaces atomically on success and preserves old file on cp failure',
      () async {
        final tmp = _createTempDir('repultion_audit_appimage_sh_');
        final fakeBin = Directory(p.join(tmp.path, 'fake_bin'))..createSync();
        final downloadOk = Directory(p.join(tmp.path, 'dl_ok'))..createSync();
        final downloadFail = Directory(p.join(tmp.path, 'dl_fail'))
          ..createSync();
        final data = Directory(p.join(tmp.path, 'data'))..createSync();
        final home = Directory(p.join(tmp.path, 'home'))..createSync();
        final scriptDir = Directory(p.join(tmp.path, 'script'))..createSync();
        final targetImage = File(p.join(tmp.path, 'Repultion.AppImage'))
          ..writeAsStringSync('old-image');
        final newImageOk = File(p.join(downloadOk.path, 'new.AppImage'))
          ..writeAsStringSync('new-image');

        final okScript = File(p.join(scriptDir.path, 'apply_ok.sh'))
          ..writeAsStringSync(buildLinuxAppImageUpdaterScript());
        final resultFile = File(p.join(data.path, 'last_update_result.json'));

        final okRes = await Process.run(
          'sh',
          [
            okScript.path,
            '999999999',
            newImageOk.path,
            targetImage.path,
            downloadOk.path,
            resultFile.path,
            '0.4.0',
          ],
          includeParentEnvironment: false,
          environment: {
            'PATH': '/usr/bin:/bin',
            'HOME': home.path,
            'XDG_STATE_HOME': p.join(tmp.path, 'state'),
          },
        ).timeout(const Duration(seconds: 20));

        expect(okRes.exitCode, 0, reason: 'stderr=${okRes.stderr}');
        expect(targetImage.readAsStringSync(), 'new-image');
        expect((targetImage.statSync().mode & 0x49) != 0, isTrue);
        final okDecoded =
            jsonDecode(resultFile.readAsStringSync()) as Map<String, dynamic>;
        expect(okDecoded['ok'], isTrue);
        expect(okDecoded['code'], 0);
        expect(okDecoded['version'], '0.4.0');

        // Failure case: fake cp corrupts staged file and exits 23.
        final fakeCp = File(p.join(fakeBin.path, 'cp'))
          ..writeAsStringSync(r'''#!/bin/sh
for last; do :; done
printf 'corrupt' >"$last" 2>/dev/null || true
exit 23
''');
        _chmod(fakeCp.path, '0755');

        final newImageFail = File(p.join(downloadFail.path, 'bad.AppImage'))
          ..writeAsStringSync('bad-image');
        final failScriptDir = Directory(p.join(tmp.path, 'script_fail'))
          ..createSync();
        final failScript = File(p.join(failScriptDir.path, 'apply_fail.sh'))
          ..writeAsStringSync(buildLinuxAppImageUpdaterScript());

        final failRes = await Process.run(
          'sh',
          [
            failScript.path,
            '999999999',
            newImageFail.path,
            targetImage.path,
            downloadFail.path,
            resultFile.path,
            '0.4.1',
          ],
          includeParentEnvironment: false,
          environment: {
            'PATH': '${fakeBin.path}:/usr/bin:/bin',
            'HOME': home.path,
            'XDG_STATE_HOME': p.join(tmp.path, 'state'),
          },
        ).timeout(const Duration(seconds: 20));

        expect(failRes.exitCode, 0, reason: 'stderr=${failRes.stderr}');
        expect(targetImage.readAsStringSync(), 'new-image');
        final leftovers = tmp
            .listSync()
            .where(
              (e) => p.basename(e.path).startsWith('.repultion_ota_appimage.'),
            )
            .toList();
        expect(leftovers, isEmpty);
        final failDecoded =
            jsonDecode(resultFile.readAsStringSync()) as Map<String, dynamic>;
        expect(failDecoded['ok'], isFalse);
        expect(failDecoded['code'], 23);
        expect(failDecoded['version'], '0.4.1');
      },
      testOn: 'linux',
    );
  });

  group('Windows updater scripts', () {
    test('inno exit code reaches the result file', () {
      final script = buildWindowsSetupUpdaterScript();
      expect(script, contains(r'$exitCode = [int]$proc.ExitCode'));
      expect(script, isNot(contains(r'$LASTEXITCODE =')));
      expect(script, contains(r'$ResultFile'));
      expect(script, contains(r'$Version'));
      expect(script, contains('ConvertTo-Json'));
      expect(script, contains(r'-code $exitCode'));
      expect(script, contains('Write-UpdateResult'));
    });

    test(
      'Windows portable script isolates elevated copy from relaunch and verifies flutter_windows.dll',
      () {
        final script = buildWindowsPortableUpdaterScript();
        expect(script, contains("'flutter_windows.dll'"));
        expect(script, contains('-Verb RunAs'));
        expect(script, contains('-Wait'));
        expect(script, contains('-ElevatedCopyOnly'));
        expect(script, contains('Move-Item'));
        expect(script, contains('backupDir'));
        expect(script, contains('ConvertTo-Json'));

        final parentCheckIdx = script.indexOf(r'if (-not $hasValidParent)');
        final runAsIdx = script.indexOf('-Verb RunAs');
        expect(parentCheckIdx, isNonNegative);
        expect(runAsIdx, greaterThan(parentCheckIdx));

        final elevatedBlockStart = script.indexOf(r'if ($ElevatedCopyOnly)');
        expect(elevatedBlockStart, isNonNegative);
        final relaunchIdx = script.indexOf(
          r'Start-Process -FilePath $AppExecutable',
        );
        expect(relaunchIdx, greaterThan(elevatedBlockStart));

        final elevatedExitIdx = script.indexOf('exit', elevatedBlockStart);
        expect(elevatedExitIdx, greaterThan(elevatedBlockStart));
        expect(elevatedExitIdx, lessThan(relaunchIdx));

        final elevatedBlock = script.substring(
          elevatedBlockStart,
          relaunchIdx,
        );
        expect(
          elevatedBlock,
          isNot(contains(r'Start-Process -FilePath $AppExecutable')),
        );
        expect(elevatedBlock, contains('Write-UpdateResult'));

        expect(runAsIdx, lessThan(relaunchIdx));
      },
    );
  });

  group('AppImage detection and handoff validation', () {
    test('APPIMAGE from parent env does not mark the install as appimage', () async {
      final tmp = _createTempDir('repultion_audit_appimage_');
      final fakeAppImage = File(p.join(tmp.path, 'parent.AppImage'))
        ..writeAsStringSync('fake');

      expect(
        await detectLinuxInstallKind(
          appImageEnv: fakeAppImage.path,
          appDirEnv: '/tmp/.mount_parent',
          executablePath: '/home/user/apps/repultion/repultion',
          fileExists: (path) async => path == fakeAppImage.path,
          ownsPackage: (_, _) async => false,
          isWritableDir: (_) async => true,
        ),
        isNot(AppInstallKind.linuxAppImage),
      );

      expect(
        await detectLinuxInstallKind(
          appImageEnv: fakeAppImage.path,
          appDirEnv: '',
          executablePath: '/tmp/.mount_parent/usr/bin/repultion',
          fileExists: (path) async => path == fakeAppImage.path,
          ownsPackage: (_, _) async => false,
          isWritableDir: (_) async => false,
        ),
        isNot(AppInstallKind.linuxAppImage),
      );

      expect(
        await detectLinuxInstallKind(
          appImageEnv: fakeAppImage.path,
          appDirEnv: '/tmp/.mount_parent',
          executablePath: '/tmp/.mount_parent_other/usr/bin/repultion',
          fileExists: (path) async => path == fakeAppImage.path,
          ownsPackage: (_, _) async => false,
          isWritableDir: (_) async => false,
        ),
        isNot(AppInstallKind.linuxAppImage),
      );

      expect(
        await detectLinuxInstallKind(
          appImageEnv: fakeAppImage.path,
          appDirEnv: '/tmp/.mount_parent',
          executablePath: '/tmp/.mount_parent/usr/bin/repultion',
          fileExists: (path) async => path == fakeAppImage.path,
          ownsPackage: (_, _) async => false,
          isWritableDir: (_) async => false,
        ),
        AppInstallKind.linuxAppImage,
      );
    });

    test('handoff rejects APPIMAGE when executable is outside APPDIR', () async {
      final tmp = _createTempDir('repultion_audit_handoff_appimage_');
      final downloads = Directory(p.join(tmp.path, 'Downloads'))..createSync();
      final fakeAppImage = File(p.join(tmp.path, 'parent.AppImage'))
        ..writeAsStringSync('original-parent-appimage');

      final payloadBytes = utf8.encode('new-appimage-bytes');
      final payloadSha = sha256Bytes(payloadBytes);
      const assetName = 'Repultion-linux-x64.AppImage';
      final sumsBytes = utf8.encode('$payloadSha  $assetName\n');
      var startedProcess = false;

      final ctrl = AppUpdateController(
        currentVersion: '0.2.0',
        operatingSystem: 'linux',
        executablePath: '/home/user/apps/repultion/repultion',
        environment: {
          'HOME': tmp.path,
          'APPIMAGE': fakeAppImage.path,
          'APPDIR': '/tmp/.mount_parent',
        },
        installKindDetector: () async => AppInstallKind.linuxAppImage,
        dataDirResolver: () async => tmp,
        tempDirResolver: () async => tmp,
        processRunner: (exe, args, {stdoutEncoding}) async {
          if (exe == 'xdg-user-dir') {
            return ProcessResult(0, 0, '${downloads.path}\n', '');
          }
          return ProcessResult(0, 0, '', '');
        },
        processStarter: (exe, args, {mode = ProcessStartMode.normal}) async {
          startedProcess = true;
          throw StateError('Should not launch AppImage updater');
        },
        httpClientFactory: () => _FakeHttpClient((uri, headers) async {
          if (uri.host == 'api.github.com') {
            final body = utf8.encode(
              jsonEncode([
                _appImageReleaseJson(
                  tag: 'v0.3.0',
                  assetName: assetName,
                  size: payloadBytes.length,
                ),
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
        }),
      );
      addTearDown(ctrl.dispose);

      await ctrl.checkForUpdates(force: true);
      expect(await ctrl.downloadAndInstall(), isFalse);
      expect(ctrl.state.errorMessage, contains('outside APPDIR'));
      expect(startedProcess, isFalse);
      expect(fakeAppImage.readAsStringSync(), 'original-parent-appimage');
      expect(File(p.join(downloads.path, assetName)).existsSync(), isTrue);
    });

    test(
      'detectLinuxInstallKind returns linuxReadOnly when parent dir is not writable or exe is at root',
      () async {
        expect(
          await detectLinuxInstallKind(
            appImageEnv: '',
            appDirEnv: '',
            executablePath: '/opt/repultion/repultion',
            ownsPackage: (_, _) async => false,
            isWritableDir: (dir) async => dir == '/opt/repultion',
          ),
          AppInstallKind.linuxReadOnly,
        );

        expect(
          await detectLinuxInstallKind(
            appImageEnv: '',
            appDirEnv: '',
            executablePath: '/repultion',
            ownsPackage: (_, _) async => false,
            isWritableDir: (_) async => true,
          ),
          AppInstallKind.linuxReadOnly,
        );

        expect(
          await detectLinuxInstallKind(
            appImageEnv: '',
            appDirEnv: '',
            executablePath: '/home/u/apps/repultion/repultion',
            ownsPackage: (_, _) async => false,
            isWritableDir: (dir) async =>
                dir == '/home/u/apps/repultion' || dir == '/home/u/apps',
          ),
          AppInstallKind.linuxPortable,
        );
      },
    );
  });

  group('last_update_result.json handling', () {
    test('readLastUpdateResult reads error and deletes result file', () async {
      final tmp = _createTempDir('repultion_audit_result_err_');
      final resultFile = File(p.join(tmp.path, 'last_update_result.json'))
        ..writeAsStringSync(
          jsonEncode({
            'ok': false,
            'code': 2,
            'message': 'disk full',
            'version': '0.2.9',
          }),
        );

      final ctrl = AppUpdateController(
        currentVersion: '0.2.0',
        operatingSystem: 'linux',
        dataDirResolver: () async => tmp,
      );
      addTearDown(ctrl.dispose);

      final result = await ctrl.readLastUpdateResult();
      expect(result, isNotNull);
      expect(result!.ok, isFalse);
      expect(result.code, 2);
      expect(result.message, 'disk full');
      expect(result.version, '0.2.9');
      expect(ctrl.state.phase, AppUpdatePhase.error);
      expect(ctrl.state.errorMessage, contains('disk full'));
      expect(ctrl.state.errorMessage, contains('0.2.9'));
      expect(resultFile.existsSync(), isFalse);
    });

    test('readLastUpdateResult deletes ok result file without error state', () async {
      final tmp = _createTempDir('repultion_audit_result_ok_');
      final resultFile = File(p.join(tmp.path, 'last_update_result.json'))
        ..writeAsStringSync(
          jsonEncode({
            'ok': true,
            'code': 0,
            'message': 'Bundle replaced successfully',
            'version': '0.2.9',
          }),
        );

      final ctrl = AppUpdateController(
        currentVersion: '0.2.9',
        operatingSystem: 'linux',
        dataDirResolver: () async => tmp,
      );
      addTearDown(ctrl.dispose);

      final result = await ctrl.readLastUpdateResult();
      expect(result, isNotNull);
      expect(result!.ok, isTrue);
      expect(result.code, 0);
      expect(ctrl.state.phase, AppUpdatePhase.idle);
      expect(ctrl.state.errorMessage, isNull);
      expect(resultFile.existsSync(), isFalse);
    });

    test('AppUpdateLastResult.fromJson rejects non-boolean ok and deletes invalid file without error', () async {
      expect(AppUpdateLastResult.fromJson(<String, dynamic>{}), isNull);
      expect(AppUpdateLastResult.fromJson({'ok': 'yes'}), isNull);
      expect(AppUpdateLastResult.fromJson({'ok': 1}), isNull);

      final tmp = _createTempDir('repultion_audit_result_bad_');
      final resultFile = File(p.join(tmp.path, 'last_update_result.json'))
        ..writeAsStringSync('{"ok":"yes","code":5}');

      final ctrl = AppUpdateController(
        currentVersion: '0.2.9',
        operatingSystem: 'linux',
        dataDirResolver: () async => tmp,
      );
      addTearDown(ctrl.dispose);

      final result = await ctrl.readLastUpdateResult();
      expect(result, isNull);
      expect(ctrl.state.phase, AppUpdatePhase.idle);
      expect(ctrl.state.errorMessage, isNull);
      expect(resultFile.existsSync(), isFalse);
    });
  });
}
