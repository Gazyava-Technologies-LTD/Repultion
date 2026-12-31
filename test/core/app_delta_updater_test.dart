import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:agy_client/core/app_updater.dart';
import 'package:agy_client/core/updates/transfer.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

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
    required List<int> bytes,
    Map<String, String> responseHeaders = const {},
  }) : _bodyBytes = bytes,
       headers = _FakeHeaders()..values.addAll(responseHeaders);

  @override
  final int statusCode;

  final List<int> _bodyBytes;

  @override
  int get contentLength => _bodyBytes.length;

  @override
  final _FakeHeaders headers;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => Stream<List<int>>.value(_bodyBytes).listen(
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

  final Future<HttpClientResponse> Function(_FakeHeaders reqHeaders) _onClose;

  @override
  final _FakeHeaders headers = _FakeHeaders();

  @override
  bool followRedirects = true;

  @override
  Future<HttpClientResponse> close() => _onClose(headers);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeHttpClient implements HttpClient {
  _FakeHttpClient(this._handler, {this.onClose});

  final Future<HttpClientResponse> Function(Uri uri, _FakeHeaders headers)
  _handler;
  final void Function()? onClose;

  @override
  bool autoUncompress = true;

  @override
  Duration? connectionTimeout;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async =>
      _FakeRequest((headers) => _handler(url, headers));

  @override
  void close({bool force = false}) {
    onClose?.call();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Uint8List _buildTestZip(Map<String, Uint8List> files) {
  final writer = ZipWriter();
  for (final entry in files.entries) {
    final nameBytes = Uint8List.fromList(utf8.encode(entry.key));
    final data = entry.value;
    final crc = ZipLayout.crc32(data);
    final template = ZipEntry(
      versionMadeBy: 20,
      versionNeeded: 20,
      flags: 0,
      method: 0, // stored (uncompressed) for deterministic byte layout
      modTime: 0,
      modDate: 0,
      crc32: crc,
      compressedSize: data.length,
      uncompressedSize: data.length,
      nameBytes: nameBytes,
      centralExtra: Uint8List(0),
      comment: Uint8List(0),
      internalAttrs: 0,
      externalAttrs: 0,
      localHeaderOffset: 0,
    );
    writer.add(template, method: 0, data: data);
  }
  return writer.finish();
}

void main() {
  group('ZipLayout & ZipPieceDownload (delta ZIP)', () {
    test(
      'assembles updated ZIP reusing unchanged entries via HTTP Range requests',
      () async {
        final tmp = await Directory.systemTemp.createTemp(
          'repultion_delta_zip_test_',
        );
        addTearDown(() async {
          if (await tmp.exists()) await tmp.delete(recursive: true);
        });

        final sharedBlob = Uint8List.fromList(
          List<int>.generate(160 * 1024, (i) => (i * 31 + 7) & 0xFF),
        );
        final oldApp = Uint8List.fromList(utf8.encode('repultion-old-binary'));
        final newApp = Uint8List.fromList(
          utf8.encode('repultion-new-binary-v2'),
        );

        final baseBytes = _buildTestZip({
          'data/flutter_assets.bin': sharedBlob,
          'repultion.exe': oldApp,
        });
        final targetBytes = _buildTestZip({
          'data/flutter_assets.bin': sharedBlob,
          'repultion.exe': newApp,
        });

        final baseFile = File(p.join(tmp.path, 'base.zip'));
        await baseFile.writeAsBytes(baseBytes, flush: true);

        var rangeRequests = 0;
        var bytesServed = 0;
        HttpClient clientFactory() => _FakeHttpClient((uri, headers) async {
          final rangeHeader = headers.value(HttpHeaders.rangeHeader);
          if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
            rangeRequests++;
            final parts = rangeHeader.substring(6).split('-');
            final start = int.parse(parts[0]);
            final end = int.parse(parts[1]);
            final slice = targetBytes.sublist(start, end + 1);
            bytesServed += slice.length;
            return _FakeResponse(
              statusCode: HttpStatus.partialContent,
              bytes: slice,
              responseHeaders: {
                HttpHeaders.contentRangeHeader:
                    'bytes $start-$end/${targetBytes.length}',
              },
            );
          }
          return _FakeResponse(statusCode: HttpStatus.ok, bytes: targetBytes);
        });

        final outFile = File(p.join(tmp.path, 'assembled.zip'));
        final result = await ZipPieceDownload.assemble(
          httpClientFactory: clientFactory,
          url: 'https://releases.example.com/Repultion-windows-x64.zip',
          userAgent: 'Repultion/0.3.0',
          base: baseFile,
          target: outFile,
          centralDirectoryFollowsData: true,
        );

        expect(result, isNotNull);
        expect(result!.total, targetBytes.length);
        expect(result.downloaded, lessThan(targetBytes.length ~/ 2));
        expect(rangeRequests, greaterThanOrEqualTo(2));
        expect(bytesServed, lessThan(targetBytes.length));
        expect(await outFile.readAsBytes(), equals(targetBytes));
      },
    );

    test('returns null when server does not support Range requests', () async {
      final tmp = await Directory.systemTemp.createTemp(
        'repultion_delta_norange_',
      );
      addTearDown(() async {
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });

      final sharedBlob = Uint8List.fromList(List<int>.filled(96 * 1024, 42));
      final zipBytes = _buildTestZip({'payload.bin': sharedBlob});
      final baseFile = File(p.join(tmp.path, 'base.zip'));
      await baseFile.writeAsBytes(zipBytes, flush: true);

      final outFile = File(p.join(tmp.path, 'out.zip'));
      final result = await ZipPieceDownload.assemble(
        httpClientFactory: () => _FakeHttpClient(
          (_, _) async =>
              _FakeResponse(statusCode: HttpStatus.ok, bytes: zipBytes),
        ),
        url: 'https://releases.example.com/update.zip',
        userAgent: 'Repultion/0.3.0',
        base: baseFile,
        target: outFile,
        centralDirectoryFollowsData: true,
      );
      expect(result, isNull);
    });
  });

  group('macOS & Linux AppImage platform detection and assets', () {
    test(
      'detectMacosInstallKind accepts writable .app bundle and rejects Volumes/Translocation',
      () async {
        expect(
          await detectMacosInstallKind(
            executablePath:
                '/Applications/Repultion.app/Contents/MacOS/repultion',
            fileExists: (path) =>
                path == '/Applications/Repultion.app/Contents/Info.plist',
            linkExists: (_) => false,
            isWritableDir: (_) async => true,
          ),
          AppInstallKind.macosBundle,
        );

        expect(
          await detectMacosInstallKind(
            executablePath:
                '/Volumes/Repultion/Repultion.app/Contents/MacOS/repultion',
            fileExists: (_) => true,
            linkExists: (_) => false,
            isWritableDir: (_) async => true,
          ),
          AppInstallKind.unsupported,
        );

        expect(
          await detectMacosInstallKind(
            executablePath:
                '/private/var/folders/xx/AppTranslocation/ABC/d/Repultion.app/Contents/MacOS/repultion',
            fileExists: (_) => true,
            linkExists: (_) => false,
            isWritableDir: (_) async => true,
          ),
          AppInstallKind.unsupported,
        );
      },
    );

    test(
      'detectLinuxInstallKind picks linuxAppImage when APPIMAGE is writable',
      () async {
        final kind = await detectLinuxInstallKind(
          executablePath: '/tmp/.mount_Repultion/usr/bin/repultion',
          environment: {
            'APPIMAGE': '/home/user/Applications/Repultion.AppImage',
          },
          fileExists: (path) async =>
              path == '/home/user/Applications/Repultion.AppImage',
          isWritableDir: (dir) async => dir == '/home/user/Applications',
          ownsPackage: (_, _) async => false,
        );
        expect(kind, AppInstallKind.linuxAppImage);
      },
    );

    test(
      'selectReleaseAsset picks architecture-matching macOS DMG and Linux AppImage',
      () {
        const assets = [
          AppUpdateAsset(
            name: 'Repultion-macos-arm64.dmg',
            downloadUrl: 'https://example.com/arm64.dmg',
            size: 100,
          ),
          AppUpdateAsset(
            name: 'Repultion-macos-x86_64.dmg',
            downloadUrl: 'https://example.com/x64.dmg',
            size: 100,
          ),
          AppUpdateAsset(
            name: 'Repultion-linux-x86_64.AppImage',
            downloadUrl: 'https://example.com/repultion.AppImage',
            size: 100,
          ),
          AppUpdateAsset(
            name: 'Repultion-linux-x64.tar.gz',
            downloadUrl: 'https://example.com/repultion.tar.gz',
            size: 100,
          ),
        ];

        expect(
          selectReleaseAsset(
            assets,
            AppInstallKind.macosBundle,
            macosArm64: true,
          )?.name,
          'Repultion-macos-arm64.dmg',
        );
        expect(
          selectReleaseAsset(
            assets,
            AppInstallKind.macosBundle,
            macosArm64: false,
          )?.name,
          'Repultion-macos-x86_64.dmg',
        );
        expect(
          selectReleaseAsset(assets, AppInstallKind.linuxAppImage)?.name,
          'Repultion-linux-x86_64.AppImage',
        );
      },
    );

    test(
      'macOS DMG and Linux AppImage updater scripts include marker, swap, and write_result',
      () {
        final macScript = buildMacosDmgUpdaterScript();
        expect(macScript, contains('MARKER_DIR/started'));
        expect(macScript, contains('/usr/bin/open -n'));
        expect(macScript, contains('restore_previous'));
        expect(macScript, contains('write_result'));

        final appImageScript = buildLinuxAppImageUpdaterScript();
        expect(appImageScript, contains('MARKER_DIR/started'));
        expect(appImageScript, contains('chmod +x'));
        expect(appImageScript, contains('relaunch_detached'));
        expect(appImageScript, contains('write_result'));
      },
    );
  });

  group('AppUpdateController auto-prompt cadence & persistence', () {
    test(
      'respects promptIntervalDays, session dedup, clock skew, and persists across restarts',
      () async {
        final tmp = await Directory.systemTemp.createTemp(
          'repultion_cadence_test_',
        );
        addTearDown(() async {
          if (await tmp.exists()) await tmp.delete(recursive: true);
        });

        var clock = DateTime.utc(2026, 5, 1, 12, 0);
        final releasesBytes = utf8.encode(
          jsonEncode([
            {
              'tag_name': 'v0.4.0',
              'name': 'v0.4.0',
              'body': 'New release notes',
              'html_url':
                  'https://github.com/Gazyava-Technologies-LTD/Repultion/releases/tag/v0.4.0',
              'published_at': '2026-05-01T10:00:00Z',
              'assets': [
                {
                  'name': 'Repultion-windows-x64.zip',
                  'browser_download_url':
                      'https://github.com/Gazyava-Technologies-LTD/Repultion/releases/download/v0.4.0/Repultion-windows-x64.zip',
                  'size': 2048,
                },
                {
                  'name': 'SHA256SUMS',
                  'browser_download_url':
                      'https://github.com/Gazyava-Technologies-LTD/Repultion/releases/download/v0.4.0/SHA256SUMS',
                  'size': 128,
                },
              ],
            },
          ]),
        );

        AppUpdateController makeController() => AppUpdateController(
          currentVersion: '0.3.0',
          operatingSystem: 'windows',
          httpClientFactory: () => _FakeHttpClient(
            (_, _) async =>
                _FakeResponse(statusCode: HttpStatus.ok, bytes: releasesBytes),
          ),
          installKindDetector: () async => AppInstallKind.windowsPortable,
          dataDirResolver: () async => tmp,
          tempDirResolver: () async => tmp,
          now: () => clock,
          updatePublicKey: '',
          fileSha256: (path) => sha256File(File(path)),
        );

        final ctrl1 = makeController();
        addTearDown(ctrl1.dispose);
        await ctrl1.checkForUpdates(force: true);

        expect(ctrl1.state.promptIntervalDays, 1);
        expect(ctrl1.shouldAutoPrompt, isTrue);

        // Mark shown -> suppressed for current session and for 1 day.
        await ctrl1.markAutoPromptShown('0.4.0');
        expect(ctrl1.shouldAutoPrompt, isFalse);

        // Change cadence to 3 days and persist.
        await ctrl1.setPromptIntervalDays(3);
        expect(ctrl1.state.promptIntervalDays, 3);

        // New session 2 days later -> still within 3-day window.
        clock = clock.add(const Duration(days: 2));
        final ctrl2 = makeController();
        addTearDown(ctrl2.dispose);
        await ctrl2.checkForUpdates(force: true);
        expect(ctrl2.state.promptIntervalDays, 3);
        expect(ctrl2.shouldAutoPrompt, isFalse);

        // 2 more days later (4 days total >= 3) -> shouldAutoPrompt becomes true.
        clock = clock.add(const Duration(days: 2));
        expect(ctrl2.shouldAutoPrompt, isTrue);

        // Off (0) disables auto-prompt completely.
        await ctrl2.setPromptIntervalDays(0);
        expect(ctrl2.shouldAutoPrompt, isFalse);
      },
    );

    test(
      'AppImage never falls back to tarball, macOS DMG never picks opposite arch, and AppImage script stages atomically with rollback',
      () {
        final tarballOnly = [
          const AppUpdateAsset(
            name: 'Repultion-linux-x64.tar.gz',
            downloadUrl: 'https://example.com/Repultion-linux-x64.tar.gz',
            size: 1024,
          ),
        ];
        expect(
          selectReleaseAsset(
            tarballOnly,
            AppInstallKind.linuxAppImage,
          ),
          isNull,
        );

        final intelOnlyDmg = [
          const AppUpdateAsset(
            name: 'Repultion-macos-x86_64.dmg',
            downloadUrl: 'https://example.com/Repultion-macos-x86_64.dmg',
            size: 2048,
          ),
        ];
        expect(
          selectReleaseAsset(
            intelOnlyDmg,
            AppInstallKind.macosBundle,
            macosArm64: true,
          ),
          isNull,
        );

        final armOnlyDmg = [
          const AppUpdateAsset(
            name: 'Repultion-macos-arm64.dmg',
            downloadUrl: 'https://example.com/Repultion-macos-arm64.dmg',
            size: 2048,
          ),
        ];
        expect(
          selectReleaseAsset(
            armOnlyDmg,
            AppInstallKind.macosBundle,
            macosArm64: false,
          ),
          isNull,
        );

        final script = buildLinuxAppImageUpdaterScript();
        expect(script, contains('STAGED="\${TARGET_APPIMAGE}.staging.\$\$"'));
        expect(script, contains('BACKUP="\${TARGET_APPIMAGE}.bak.\$\$"'));
        expect(script, contains('restore_backup'));
        expect(script, isNot(contains('cp -f -- "\$NEW_APPIMAGE" "\$TARGET_APPIMAGE"')));
      },
    );

    test(
      'ZipPieceDownload._probe rejects invalid or overrunning 206 responses instead of hanging',
      () async {
        final tmp = await Directory.systemTemp.createTemp(
          'repultion_delta_bad206_',
        );
        addTearDown(() async {
          if (await tmp.exists()) await tmp.delete(recursive: true);
        });
        final zipBytes = _buildTestZip({
          'payload.bin': Uint8List.fromList(List<int>.filled(64 * 1024, 9)),
        });
        final baseFile = File(p.join(tmp.path, 'base.zip'));
        await baseFile.writeAsBytes(zipBytes, flush: true);

        // 206 claiming bytes 0-99/1000 instead of 0-0 -> rejected (returns null).
        final out1 = File(p.join(tmp.path, 'out1.zip'));
        final badRange = await ZipPieceDownload.assemble(
          httpClientFactory: () => _FakeHttpClient(
            (_, _) async => _FakeResponse(
              statusCode: HttpStatus.partialContent,
              bytes: Uint8List(100),
              responseHeaders: const {
                HttpHeaders.contentRangeHeader: 'bytes 0-99/1000',
              },
            ),
          ),
          url: 'https://releases.example.com/update.zip',
          userAgent: 'Repultion/0.3.0',
          base: baseFile,
          target: out1,
          centralDirectoryFollowsData: true,
        );
        expect(badRange, isNull);

        // 206 header says 0-0/1000 but body overruns with >1 byte -> rejected.
        final out2 = File(p.join(tmp.path, 'out2.zip'));
        final overrun = await ZipPieceDownload.assemble(
          httpClientFactory: () => _FakeHttpClient(
            (_, _) async => _FakeResponse(
              statusCode: HttpStatus.partialContent,
              bytes: Uint8List(16),
              responseHeaders: const {
                HttpHeaders.contentRangeHeader: 'bytes 0-0/1000',
              },
            ),
          ),
          url: 'https://releases.example.com/update.zip',
          userAgent: 'Repultion/0.3.0',
          base: baseFile,
          target: out2,
          centralDirectoryFollowsData: true,
        );
        expect(overrun, isNull);
      },
    );

    test(
      'late delta download completion does not clear cancellation ownership of a newer download',
      () async {
        final tmp = await Directory.systemTemp.createTemp(
          'repultion_transfer_owner_',
        );
        addTearDown(() async {
          if (await tmp.exists()) await tmp.delete(recursive: true);
        });
        final baseFile = File(p.join(tmp.path, 'base.zip'));
        await baseFile.writeAsBytes(
          _buildTestZip({'a.bin': Uint8List.fromList(List<int>.filled(32 * 1024, 1))}),
          flush: true,
        );

        final gateA = Completer<void>();
        final gateB = Completer<void>();
        var closedB = false;
        var clientCount = 0;

        final transfer = AppUpdateTransfer(
          httpClientFactory: () {
            final idx = ++clientCount;
            return _FakeHttpClient(
              (_, _) async {
                if (idx == 1) {
                  await gateA.future;
                  return _FakeResponse(
                    statusCode: HttpStatus.ok,
                    bytes: Uint8List(0),
                  );
                }
                await gateB.future;
                return _FakeResponse(
                  statusCode: HttpStatus.ok,
                  bytes: Uint8List(0),
                );
              },
              onClose: () {
                if (idx == 2) closedB = true;
              },
            );
          },
          currentVersion: () => '0.3.0',
          isCancelled: (_) => false,
        );

        final futA = transfer.downloadDeltaZip(
          'https://releases.example.com/a.zip',
          baseZip: baseFile,
          target: File(p.join(tmp.path, 'a.out')),
          generation: 1,
          onProgress: (_, _) {},
        );
        await Future<void>.delayed(Duration.zero);

        final futB = transfer.downloadDeltaZip(
          'https://releases.example.com/b.zip',
          baseZip: baseFile,
          target: File(p.join(tmp.path, 'b.out')),
          generation: 2,
          onProgress: (_, _) {},
        );
        await Future<void>.delayed(Duration.zero);

        // Complete A late while B is still active.
        gateA.complete();
        await futA;

        // Cancelling active transfer MUST still close B's client.
        transfer.cancel();
        expect(closedB, isTrue);

        gateB.complete();
        await futB;
      },
    );
  });
}
