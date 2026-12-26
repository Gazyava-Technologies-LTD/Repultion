import 'dart:convert';
import 'dart:io';

import 'package:agy_client/core/app_updater.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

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
      tags: const ['system'],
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
      tags: const ['system'],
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
      tags: const ['system'],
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
      tags: const ['system'],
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
      tags: const ['system'],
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
      tags: const ['system'],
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

  group('Linux install kind validation', () {
    test(
      'detectLinuxInstallKind returns linuxReadOnly when parent dir is not writable or exe is at root',
      () async {
        expect(
          await detectLinuxInstallKind(
            executablePath: '/opt/repultion/repultion',
            ownsPackage: (_, _) async => false,
            isWritableDir: (dir) async => dir == '/opt/repultion',
          ),
          AppInstallKind.linuxReadOnly,
        );

        expect(
          await detectLinuxInstallKind(
            executablePath: '/repultion',
            ownsPackage: (_, _) async => false,
            isWritableDir: (_) async => true,
          ),
          AppInstallKind.linuxReadOnly,
        );

        expect(
          await detectLinuxInstallKind(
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
