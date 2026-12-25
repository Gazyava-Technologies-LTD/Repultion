import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/update_checker.dart';

class _OfflineClient implements HttpClient {
  _OfflineClient(this.failure);

  final StateError failure;

  @override
  set autoUncompress(bool value) {}

  @override
  set connectionTimeout(Duration? value) {}

  @override
  set findProxy(String Function(Uri url)? f) {}

  @override
  Future<HttpClientRequest> getUrl(Uri url) async => throw failure;

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  for (final trusted in [false, true]) {
    test(
      'install verifies an existing signed-platform binary (trusted: $trusted)',
      () async {
        final root = Directory.systemTemp.createTempSync(
          'agy-install-signature-',
        );
        addTearDown(() => root.deleteSync(recursive: true));
        const release = HubReleaseInfo(
          version: '2.1.0',
          executionId: 'fixture',
        );
        final dest = Directory(p.join(root.path, release.version))
          ..createSync();
        final bin = File(p.join(dest.path, languageServerBinaryName()));
        final header = ByteData(88);
        if (Platform.isWindows) {
          header.setUint16(0, 0x4d5a);
          header.setUint32(60, 64, Endian.little);
          header.setUint32(64, 0x50450000);
          header.setUint16(
            68,
            Abi.current() == Abi.windowsArm64 ? 0xaa64 : 0x8664,
            Endian.little,
          );
        } else {
          header.setUint32(0, 0xcffaedfe);
          header.setUint32(
            4,
            Abi.current() == Abi.macosArm64 ? 0x0100000c : 0x01000007,
            Endian.little,
          );
          header.setUint32(12, 2, Endian.little);
        }
        bin.writeAsBytesSync(header.buffer.asUint8List());
        File(p.join(dest.path, '.install-size')).writeAsStringSync('88');
        File(p.join(dest.path, 'version.txt'))
            .writeAsStringSync(release.version);

        final verified = <String>[];
        final offline = StateError('download unavailable');
        final result = HttpOverrides.runZoned(
          () => installLanguageServerVersion(
            release,
            managedRootOverride: root,
            signatureCommandRunner: (_, args, {environment}) async {
              verified.add(environment?['AGY_VERIFY_PATH'] ?? args.last);
              if (Platform.isWindows) {
                return ProcessResult(
                  0,
                  0,
                  jsonEncode({
                    'status': trusted ? 'Valid' : 'HashMismatch',
                    'subject': 'O=Google LLC',
                  }),
                  '',
                );
              }
              if (args.first == '--verify') {
                return ProcessResult(0, trusted ? 0 : 1, '', '');
              }
              return ProcessResult(
                0,
                0,
                '',
                'Authority=Developer ID Application: Google LLC\n'
                    'TeamIdentifier=EQHXZ8M8AV\n',
              );
            },
          ),
          createHttpClient: (_) => _OfflineClient(offline),
        );
        if (trusted) {
          expect(await result, bin.path);
        } else {
          await expectLater(
            result,
            throwsA(
              anyOf(
                same(offline),
                isStateError.having(
                  (e) => e.message,
                  'message',
                  contains('7-Zip'),
                ),
              ),
            ),
          );
        }
        expect(
          verified,
          List.filled(trusted && Platform.isMacOS ? 2 : 1, bin.path),
        );
      },
      skip: !Platform.isWindows && !Platform.isMacOS ? 'Requires Windows or macOS signature verifier' : false,
    );
  }

  group('language_server signature', () {
    const path = "test dir/language_server 'fixture'";

    for (final (label, status, subject, error) in [
      ('Google', 'Valid', 'CN=Google LLC, O=Google LLC, C=US', null),
      ('quoted Google', 'Valid', 'CN="Company, Inc.", O="Google LLC"', null),
      ('tampered', 'HashMismatch', 'O=Google LLC', 'invalid'),
      ('foreign signer', 'Valid', 'O=Other Corp', 'Google LLC'),
      ('similar organization', 'Valid', 'O=Google LLC Fake', 'Google LLC'),
      (
        'organization text inside CN',
        'Valid',
        'CN="Other Corp, O=Google LLC", O=Other Corp',
        'Google LLC',
      ),
      (
        'escaped comma inside CN',
        'Valid',
        r'CN=Other Corp\, O=Google LLC, O=Other Corp',
        'Google LLC',
      ),
    ]) {
      test('Authenticode $label', () async {
        final verification = verifyLanguageServerSignature(
          path,
          operatingSystem: 'windows',
          runCommand: (executable, args, {environment}) async {
            expect(p.windows.basename(executable), 'powershell.exe');
            expect(args.take(3), ['-NoProfile', '-NonInteractive', '-Command']);
            expect(args.last, contains(r'-LiteralPath $env:AGY_VERIFY_PATH'));
            expect(args.last, isNot(contains(path)));
            expect(environment, {'AGY_VERIFY_PATH': path});
            return ProcessResult(
              0,
              0,
              jsonEncode({'status': status, 'subject': subject}),
              '',
            );
          },
        );
        if (error == null) {
          await verification;
        } else {
          await expectLater(
            verification,
            throwsA(
              isFormatException.having(
                (e) => e.message,
                'message',
                contains(error),
              ),
            ),
          );
        }
      });
    }

    test('Authenticode rejects unreadable verifier output', () async {
      await expectLater(
        verifyLanguageServerSignature(
          path,
          operatingSystem: 'windows',
          runCommand: (executable, args, {environment}) async =>
              ProcessResult(0, 0, 'not JSON', ''),
        ),
        throwsA(
          isFormatException.having(
            (e) => e.message,
            'message',
            contains('unreadable signature result'),
          ),
        ),
      );
    });

    for (final (label, verifyExit, displayExit, authority, teamId, error) in [
      ('Google', 0, 0, 'Google LLC', 'EQHXZ8M8AV', null),
      ('Google with team', 0, 0, 'Google LLC (EQHXZ8M8AV)', 'EQHXZ8M8AV', null),
      ('wrong team id', 0, 0, 'Google LLC (ABC123DE45)', 'ABC123DE45', 'Google LLC'),
      ('tampered', 1, 0, 'Google LLC', 'EQHXZ8M8AV', 'invalid'),
      ('display failure', 0, 1, 'Google LLC', 'EQHXZ8M8AV', 'inspect'),
      ('foreign signer', 0, 0, 'Other Corp', 'OTHER12345', 'Google LLC'),
      ('similar authority', 0, 0, 'Google LLC Fake', 'EQHXZ8M8AV', 'Google LLC'),
    ]) {
      test('codesign $label', () async {
        final calls = <List<String>>[];
        final verification = verifyLanguageServerSignature(
          path,
          operatingSystem: 'macos',
          runCommand: (executable, args, {environment}) async {
            expect(p.posix.basename(executable), 'codesign');
            calls.add(args);
            if (calls.length == 1) return ProcessResult(0, verifyExit, '', '');
            return ProcessResult(
              0,
              displayExit,
              '',
              'Authority=Developer ID Application: $authority\n'
                  'Authority=Developer ID Certification Authority\n'
                  'TeamIdentifier=$teamId\n',
            );
          },
        );
        if (error == null) {
          await verification;
        } else {
          await expectLater(
            verification,
            throwsA(
              isFormatException.having(
                (e) => e.message,
                'message',
                contains(error),
              ),
            ),
          );
        }
        expect(calls, [
          [
            '--verify',
            '--strict',
            '--deep',
            '-R=anchor apple generic and certificate leaf[subject.OU] = "EQHXZ8M8AV"',
            path,
          ],
          if (verifyExit == 0) ['-dv', '--verbose=2', path],
        ]);
      });
    }

    for (final (os, tool) in [('windows', 'PowerShell'), ('macos', 'codesign')]) {
      test('$tool unavailable rejects installation', () async {
        await expectLater(
          verifyLanguageServerSignature(
            path,
            operatingSystem: os,
            runCommand: (executable, args, {environment}) async {
              throw ProcessException(executable, args, 'Executable not found');
            },
          ),
          throwsA(
            isStateError.having(
              (e) => e.message,
              'message',
              allOf(contains('Cannot verify'), contains(tool)),
            ),
          ),
        );
      });
    }

    test('Linux does not launch a signature verifier', () async {
      await verifyLanguageServerSignature(
        path,
        operatingSystem: 'linux',
        runCommand: (executable, args, {environment}) async {
          fail('Unexpected signature verifier: $executable');
        },
      );
    });
  });

  group('compareSemver matrix', () {
    final pairs = [
      ('2.41.1', '2.41.0', 1),
      ('2.41.0', '2.41.1', -1),
      ('2.41.1', '2.41.1', 0),
      ('v2.41.1', '2.41.1', 0),
      ('V2.42.0', 'v2.41.9', 1),
      ('2.10.0', '2.9.9', 1),
      ('2.9.9', '2.10.0', -1),
      ('2.41', '2.41.0', 0),
      ('2.41.0.1', '2.41.0', 1),
      ('3.0.0', '2.99.99', 1),
      ('2.41.1-beta1', '2.41.0', 1),
      ('', '1.0.0', -1),
      ('', '', 0),
    ];

    for (final (a, b, expectedSign) in pairs) {
      test('compareSemver("$a", "$b") sign == $expectedSign', () {
        final cmp = compareSemver(a, b);
        if (expectedSign == 0) {
          expect(cmp, 0);
        } else if (expectedSign > 0) {
          expect(cmp, greaterThan(0));
        } else {
          expect(cmp, lessThan(0));
        }
      });
    }
  });

  group('parseHubReleaseFromApi matrix', () {
    test('parses valid hub release and computes downloadUrl when executionId present', () {
      final status = parseHubReleaseFromApi(
        {
          'latest': {
            'hub': {'version': '2.41.1', 'date': '2026-12-15'},
          },
          'releases': [
            {'product': 'hub', 'version': '2.41.1', 'date': '2026-12-15'},
          ],
        },
        currentVersion: '2.39.0',
        executionIds: const {'2.41.1': 'exec-abc-123'},
      );
      expect(status.latestVersion, '2.41.1');
      expect(status.updateAvailable, isTrue);
      final rel = status.releaseByVersion('2.41.1');
      expect(rel, isNotNull);
      expect(rel!.canDirectInstall, isTrue);
      expect(
        hubPackageDownloadUrl(rel.version, rel.executionId),
        contains('2.41.1-exec-abc-123'),
      );
    });

    test('handles empty feed cleanly without throwing', () {
      final status = parseHubReleaseFromApi(const {});
      expect(status.latestVersion, '');
      expect(status.releases, isEmpty);
      expect(status.updateAvailable, isFalse);
    });

    test('canDirectInstall is false when executionId missing', () {
      final status = parseHubReleaseFromApi({
        'latest': {
          'hub': {'version': '2.40.0', 'date': '2026-12-11'},
        },
        'releases': [
          {'product': 'hub', 'version': '2.40.0', 'date': '2026-12-11'},
        ],
      });
      final rel = status.releaseByVersion('2.40.0');
      expect(rel, isNotNull);
      expect(rel!.canDirectInstall, isFalse);
      expect(rel.executionId, isEmpty);
    });
  });

  group('parseAppChangelogMarkdown and changelogBetweenVersions matrix', () {
    const sampleMd = '''
# Changelog

## Antigravity App

### [v2.41.1](/releases?tab=hub&version=2.41.1)

December 15, 2026

**Fixes:**
* Fixed log rewriting
* Fixed DB writes

### [v2.41.0](/releases?tab=hub&version=2.41.0)

December 14, 2026

**Improvements:**
* Faster startup

### [v2.39.0](/releases?tab=hub&version=2.39.0)

December 8, 2026

**Patches:**
* Patch 1
''';

    test('parses sections and ignores text before ## Antigravity App', () {
      final parsed = parseAppChangelogMarkdown(sampleMd);
      expect(parsed.keys, containsAll(['2.41.1', '2.41.0', '2.39.0']));
      expect(parsed['2.41.1']!.fixes.length, 2);
      expect(parsed['2.41.0']!.improvements, ['Faster startup']);
      expect(parsed['2.39.0']!.patches, ['Patch 1']);
    });

    test('changelogBetweenVersions handles upgrade, downgrade, and empty bounds', () {
      final parsed = parseAppChangelogMarkdown(sampleMd);
      final status = parseHubReleaseFromApi(
        {
          'latest': {
            'hub': {'version': '2.41.1', 'date': '2026-12-15'},
          },
          'releases': [
            {'product': 'hub', 'version': '2.41.1', 'date': '2026-12-15'},
            {'product': 'hub', 'version': '2.41.0', 'date': '2026-12-14'},
            {'product': 'hub', 'version': '2.39.0', 'date': '2026-12-08'},
          ],
        },
        changelogNotes: parsed,
      );
      final up = changelogBetweenVersions(status.releases, '2.39.0', '2.41.1');
      expect(up.map((r) => r.version).toList(), ['2.41.1', '2.41.0']);

      final down = changelogBetweenVersions(status.releases, '2.41.1', '2.39.0');
      expect(down.map((r) => r.version).toList(), ['2.41.1', '2.41.0']);

      final same = changelogBetweenVersions(status.releases, '2.41.1', '2.41.1');
      expect(same.map((r) => r.version).toList(), ['2.41.1']);
    });
  });

  group('detectInstalledAntigravityVersion and scanInstalledBackends', () {
    test('detects version from version.txt, package.json, and app.asar', () {
      final root = Directory.systemTemp.createTempSync('agy_ver_matrix_');
      addTearDown(() => root.deleteSync(recursive: true));

      // 1. version.txt
      final d1 = Directory(p.join(root.path, 'v1'))..createSync();
      File(p.join(d1.path, 'version.txt')).writeAsStringSync('2.41.1\n');
      final bin1 = File(p.join(d1.path, 'language_server.exe'))..writeAsBytesSync([0]);
      expect(detectInstalledAntigravityVersion(bin1.path), '2.41.1');

      // 2. resources/app/package.json
      final d2 = Directory(p.join(root.path, 'v2', 'resources', 'bin'))..createSync(recursive: true);
      final appPkgDir = Directory(p.join(root.path, 'v2', 'resources', 'app'))..createSync();
      File(p.join(appPkgDir.path, 'package.json')).writeAsStringSync('{"version":"2.40.1"}');
      final bin2 = File(p.join(d2.path, 'language_server.exe'))..writeAsBytesSync([0]);
      expect(detectInstalledAntigravityVersion(bin2.path), '2.40.1');

      // 3. resources/app.asar
      final d3 = Directory(p.join(root.path, 'v3', 'resources', 'bin'))..createSync(recursive: true);
      final pkgJson = utf8.encode('{"version":"2.39.0"}');
      final headerJson = utf8.encode(
        jsonEncode({
          'files': {
            'package.json': {'size': pkgJson.length, 'offset': '0'},
          },
        }),
      );
      final hdrLen = headerJson.length;
      final asar = BytesBuilder()
        ..add((ByteData(4)..setUint32(0, 4, Endian.little)).buffer.asUint8List())
        ..add((ByteData(4)..setUint32(0, hdrLen + 8, Endian.little)).buffer.asUint8List())
        ..add((ByteData(4)..setUint32(0, hdrLen + 4, Endian.little)).buffer.asUint8List())
        ..add((ByteData(4)..setUint32(0, hdrLen, Endian.little)).buffer.asUint8List())
        ..add(headerJson)
        ..add(pkgJson);
      File(p.join(root.path, 'v3', 'resources', 'app.asar')).writeAsBytesSync(asar.toBytes());
      final bin3 = File(p.join(d3.path, 'language_server.exe'))..writeAsBytesSync([0]);
      expect(detectInstalledAntigravityVersion(bin3.path), '2.39.0');

      // 4. missing / invalid
      expect(detectInstalledAntigravityVersion(null), '');
      expect(detectInstalledAntigravityVersion(p.join(root.path, 'nope.exe')), '');
    });

    test('scanInstalledBackends sorts descending, marks active, and respects custom root', () {
      final root = Directory.systemTemp.createTempSync('agy_scan_matrix_');
      addTearDown(() => root.deleteSync(recursive: true));
      final binName = languageServerBinaryName();

      for (final ver in ['2.38.0', '2.41.1', '2.40.0']) {
        final d = Directory(p.join(root.path, ver))..createSync(recursive: true);
        File(p.join(d.path, 'version.txt')).writeAsStringSync(ver);
        File(p.join(d.path, binName)).writeAsBytesSync([1, 2, 3]);
      }
      // Empty dir without binary must be ignored
      Directory(p.join(root.path, '2.99.0')).createSync();

      final active = p.join(root.path, '2.40.0', binName);
      final list = scanInstalledBackends(
        activeBinaryPath: active,
        managedRootOverride: root,
      );
      expect(list.map((b) => b.version).toList(), ['2.41.1', '2.40.0', '2.38.0']);
      expect(
        list.where((b) => b.binaryPath == active).map((b) => b.version).toList(),
        ['2.40.0'],
      );
      expect(list.every((b) => b.source == 'managed'), isTrue);
    });
  });
}
