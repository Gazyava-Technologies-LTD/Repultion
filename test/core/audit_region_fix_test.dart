import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:agy_client/core/controllers/settings.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/update_checker.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _StatusBackend extends FakeNativeBackend {
  _StatusBackend({this.initialPid})
    : super(
        supportsEventWakeup: true,
        initialSettings: const ClientSettings(autoStartServer: false),
      );

  final int? initialPid;
  int synchronousReads = 0;

  @override
  ServerStatus getServerStatus() => initialPid == null
      ? super.getServerStatus()
      : ServerStatus(state: 'error', pid: initialPid);

  @override
  Map<String, dynamic> getAlphaGateState() {
    synchronousReads++;
    return super.getAlphaGateState();
  }

  void emitStatus(int pid) => enqueueEvent(
    CoreEvent(
      type: 'serverStatus',
      raw: {
        'type': 'serverStatus',
        'status': {'state': 'error', 'pid': pid},
      },
    ),
  );
}

const _release = HubReleaseInfo(version: '2.0.5', executionId: 'fixture');

class _SettingsReadController extends HermeticTestController {
  _SettingsReadController({
    required super.backend,
    required super.readAlphaGateState,
    super.managedBackendsDir,
  });

  Future<bool> saveWithBackendRead(NativeBackendsReader read) {
    settingsController.debugPersistClientSettings = (_, next) async => next;
    settingsController.debugReadNativeBackends = read;
    return settingsController.saveClientSettings(
      settings.copyWith(alphaChannelOverride: true),
    );
  }
}

class _ReinstallController extends HermeticTestController {
  _ReinstallController({
    required FakeNativeBackend backend,
    required Directory root,
  }) : super(backend: backend, managedBackendsDir: root.path);

  set signatureCommandRunner(SignatureCommandRunner command) {
    backendUpdates.debugSignatureCommandRunner = command;
  }

  void addRelease() {
    backendUpdates.backendUpdateStatus = backendUpdateStatus.copyWith(
      releases: [_release],
    );
  }
}

class _PackageClient implements HttpClient {
  _PackageClient(this.readPackage);

  final Future<List<int>> Function() readPackage;

  @override
  set autoUncompress(bool value) {}

  @override
  set connectionTimeout(Duration? value) {}

  @override
  set findProxy(String Function(Uri url)? f) {}

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    expect(url.host, 'storage.googleapis.com');
    return _PackageRequest(await readPackage());
  }

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _PackageRequest implements HttpClientRequest {
  _PackageRequest(this.bytes);

  final List<int> bytes;

  @override
  final HttpHeaders headers = _PackageHeaders();

  @override
  Future<HttpClientResponse> close() async => _PackageResponse(bytes);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _PackageHeaders implements HttpHeaders {
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _PackageResponse extends Stream<List<int>> implements HttpClientResponse {
  _PackageResponse(this.bytes);

  final List<int> bytes;

  @override
  int get statusCode => HttpStatus.ok;

  @override
  int get contentLength => bytes.length;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => Stream.value(bytes).listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

List<int> _package(List<int> fixture) {
  final header = Uint8List(512);
  void write(int offset, String value) =>
      header.setAll(offset, ascii.encode(value));
  write(0, 'antigravity/resources/bin/language_server');
  write(100, '0000755\x00');
  write(108, '0000000\x00');
  write(116, '0000000\x00');
  write(124, '${fixture.length.toRadixString(8).padLeft(11, '0')}\x00');
  write(136, '00000000000\x00');
  write(148, '        ');
  header[156] = 48;
  write(257, 'ustar\x00');
  write(263, '00');
  final checksum = header.fold(0, (total, byte) => total + byte);
  write(148, '${checksum.toRadixString(8).padLeft(6, '0')}\x00 ');
  final body = Uint8List(512)..setAll(0, fixture);
  return gzip.encode([...header, ...body, ...Uint8List(1024)]);
}

Uint8List _linuxHeaderFixture() {
  // Only the header is synthetic ELF data. The fixture cannot be run.
  return (ByteData(64)
        ..setUint32(0, 0x7f454c46)
        ..setUint8(4, 2)
        ..setUint8(5, 1)
        ..setUint16(16, 2, Endian.little)
        ..setUint16(
          18,
          Abi.current() == Abi.linuxArm64 ? 183 : 62,
          Endian.little,
        ))
      .buffer
      .asUint8List();
}

void main() {
  test(
    'server status burst reads alpha state off the ui isolate at most twice',
    () async {
      final backend = _StatusBackend();
      final pending = <Completer<Map<String, dynamic>>>[];
      final firstRead = Completer<void>();
      final lastRead = Completer<void>();
      var initialize = true;
      final controller = createHermeticController(
        backend: backend,
        readAlphaGateState: () {
          if (initialize) return Future.value({'state': 'unpatched'});
          final result = Completer<Map<String, dynamic>>();
          pending.add(result);
          if (pending.length == 1) firstRead.complete();
          if (pending.length == 2) lastRead.complete();
          return result.future;
        },
      );
      addTearDown(controller.dispose);
      await controller.initialize();
      initialize = false;

      final lastStatus = Completer<void>();
      controller.serverChanges.addListener(() {
        if (controller.serverStatus.pid == 5 && !lastStatus.isCompleted) {
          lastStatus.complete();
        }
      });
      backend.emitStatus(1);
      await firstRead.future.timeout(const Duration(seconds: 10));
      for (var pid = 2; pid <= 5; pid++) {
        backend.emitStatus(pid);
      }
      await lastStatus.future.timeout(const Duration(seconds: 10));

      final finished = controller.refreshAlphaGateState();
      pending.first.complete({'state': 'patched'});
      await lastRead.future.timeout(const Duration(seconds: 10));
      expect(controller.alphaGateState, 'unpatched');
      pending.last.complete({'state': 'unknown'});
      await finished.timeout(const Duration(seconds: 10));

      expect(backend.synchronousReads, 0);
      expect(pending, hasLength(2));
      expect(controller.alphaGateState, 'unknown');
    },
  );

  test('a late alpha status after disposal is ignored', () async {
    final backend = _StatusBackend();
    final started = Completer<void>();
    final pending = Completer<Map<String, dynamic>>();
    var initialize = true;
    final controller = createHermeticController(
      backend: backend,
      readAlphaGateState: () {
        if (initialize) return Future.value({'state': 'unpatched'});
        started.complete();
        return pending.future;
      },
    );
    addTearDown(controller.dispose);
    await controller.initialize();
    initialize = false;

    final refresh = controller.refreshAlphaGateState();
    await started.future.timeout(const Duration(seconds: 10));
    controller.dispose();
    pending.complete({'state': 'patched'});
    await refresh.timeout(const Duration(seconds: 10));

    expect(controller.alphaGateState, 'unpatched');
    expect(backend.synchronousReads, 0);
  });

  for (final settingsFirst in [true, false]) {
    test(
      'newer alpha status wins when settings finishes ${settingsFirst ? 'first' : 'last'}',
      () async {
        final settingsStarted = Completer<void>();
        final statusStarted = Completer<void>();
        final settingsResult = Completer<NativeBackends>();
        final statusResult = Completer<Map<String, dynamic>>();
        var initialize = true;
        final controller = _SettingsReadController(
          backend: _StatusBackend(),
          readAlphaGateState: () {
            if (initialize) return Future.value({'state': 'unpatched'});
            statusStarted.complete();
            return statusResult.future;
          },
        );
        addTearDown(controller.dispose);
        await controller.initialize();
        initialize = false;
        final saved = controller.saveWithBackendRead((_, _, _, _) {
          settingsStarted.complete();
          return settingsResult.future;
        });
        await settingsStarted.future.timeout(const Duration(seconds: 10));
        final status = controller.refreshAlphaGateState();
        await statusStarted.future.timeout(const Duration(seconds: 10));

        void finishSettings() => settingsResult.complete((
          discovered: null,
          version: '',
          installed: <InstalledBackendVersion>[],
          alpha: {'state': 'unknown'},
        ));
        if (settingsFirst) {
          finishSettings();
          expect(await saved, isTrue);
          expect(controller.alphaGateState, 'unknown');
        }
        statusResult.complete({'state': 'patched'});
        await status;
        if (!settingsFirst) {
          finishSettings();
          expect(await saved, isTrue);
        }
        expect(controller.alphaGateState, 'patched');
      },
    );
  }

  for (final statusFirst in [true, false]) {
    test(
      'late settings response from a previous PID leaves discovery unchanged '
      'when the new status finishes ${statusFirst ? 'first' : 'last'}',
      () async {
        final root = await Directory.systemTemp.createTemp(
          'agy-late-discovery-',
        );
        addTearDown(() => root.delete(recursive: true));
        final binary = await File(p.join(root.path, languageServerBinaryName()))
            .writeAsString('inert discovery fixture');
        final previousInstall = InstalledBackendVersion(
          version: '2.0.5',
          binaryPath: binary.path,
          source: 'system',
        );
        final settingsStarted = Completer<void>();
        final settingsResult = Completer<NativeBackends>();
        final statusStarted = Completer<void>();
        final statusResult = Completer<Map<String, dynamic>>();
        var initialize = true;
        final backend = _StatusBackend(initialPid: 1);
        final controller = _SettingsReadController(
          backend: backend,
          readAlphaGateState: () {
            if (initialize) return Future.value({'state': 'unpatched'});
            statusStarted.complete();
            return statusResult.future;
          },
        );
        addTearDown(controller.dispose);
        await controller.initialize();
        expect(controller.serverStatus.pid, 1);
        initialize = false;
        final saved = controller.saveWithBackendRead((_, _, _, _) {
          settingsStarted.complete();
          return settingsResult.future;
        });
        await settingsStarted.future.timeout(const Duration(seconds: 10));
        backend.emitStatus(2);
        await statusStarted.future.timeout(const Duration(seconds: 10));
        final refreshed = controller.refreshAlphaGateState();
        expect(controller.serverStatus.pid, 2);

        Future<void> finishStatus() async {
          statusResult.complete({'state': 'patched'});
          await refreshed.timeout(const Duration(seconds: 10));
        }

        if (statusFirst) await finishStatus();
        settingsResult.complete((
          discovered: binary.path,
          version: '',
          installed: [previousInstall],
          alpha: {'state': 'unknown'},
        ));
        expect(await saved.timeout(const Duration(seconds: 10)), isTrue);
        expect(
          {
            'path': controller.discoveredBinaryPath,
            'active': controller.activeBackendBinaryPath,
            'installed': controller.backendUpdateStatus.installedBackends,
          },
          {
            'path': null,
            'active': null,
            'installed': <InstalledBackendVersion>[],
          },
        );
        if (!statusFirst) await finishStatus();
        expect(controller.alphaGateState, 'patched');
      },
    );
  }

  for (final (label, readNewerStatus, statusMatchesDiscovery) in [
    ('adopts the discovered version and its alpha status', false, false),
    ('replaces alpha for the previous path', true, false),
    ('keeps newer alpha for the discovered path', true, true),
  ]) {
    test('a current settings snapshot $label', () async {
      final root = await Directory.systemTemp.createTemp(
        'agy-discovery-current-',
      );
      addTearDown(() => root.delete(recursive: true));
      final version = await Directory(p.join(root.path, _release.version))
          .create();
      final binary = await File(
        p.join(version.path, languageServerBinaryName()),
      ).writeAsString('inert managed discovery fixture');
      final installed = InstalledBackendVersion(
        version: _release.version,
        binaryPath: binary.path,
        source: 'managed',
      );
      final settingsStarted = Completer<void>();
      final settingsResult = Completer<NativeBackends>();
      final controller = _SettingsReadController(
        backend: _StatusBackend(),
        managedBackendsDir: root.path,
        readAlphaGateState: () async => {
          'state': 'unpatched',
          if (statusMatchesDiscovery) 'binaryPath': binary.path,
        },
      );
      addTearDown(controller.dispose);
      await controller.initialize();
      expect(controller.discoveredBinaryPath, isNull);

      final saved = controller.saveWithBackendRead((_, _, _, _) {
        settingsStarted.complete();
        return settingsResult.future;
      });
      await settingsStarted.future.timeout(const Duration(seconds: 10));
      if (readNewerStatus) await controller.refreshAlphaGateState();
      settingsResult.complete((
        discovered: binary.path,
        version: _release.version,
        installed: [installed],
        alpha: {'state': 'patched', 'canRestore': false},
      ));
      expect(await saved.timeout(const Duration(seconds: 10)), isTrue);
      expect(controller.discoveredBinaryPath, binary.path);
      expect(controller.activeBackendBinaryPath, binary.path);
      expect(controller.backendUpdateStatus.currentVersion, _release.version);
      expect(controller.backendUpdateStatus.installedBackends, [installed]);
      expect(
        controller.alphaGateState,
        statusMatchesDiscovery ? 'unpatched' : 'patched',
      );
      expect(
        controller.backendNeedsReinstall(installed),
        !statusMatchesDiscovery,
      );
    });
  }

  test('alpha copies are not listed as installed backends', () async {
    final root = await Directory.systemTemp.createTemp(
      'agy-original-backends-',
    );
    addTearDown(() => root.delete(recursive: true));
    final managed = await Directory(p.join(root.path, 'managed')).create();
    final version = await Directory(p.join(managed.path, '2.0.5')).create();
    await File(p.join(version.path, 'version.txt')).writeAsString('2.0.5');
    final original = await File(
      p.join(version.path, languageServerBinaryName()),
    ).writeAsString('original fixture');
    final managedCopy = await File(
      p.join(version.path, 'language_server.patched.exe'),
    ).writeAsString('copy fixture');
    final externalCopy = await File(
      p.join(root.path, 'language_server.patched.exe'),
    ).writeAsString('copy fixture');

    final installed = scanInstalledBackends(
      activeBinaryPath: managedCopy.path,
      discoveredBinaryPath: externalCopy.path,
      managedRootOverride: managed,
    );

    expect(installed.map((item) => item.binaryPath), [original.path]);
  });
  test(
    'switching to an installed version verifies the original binary',
    () async {
      final root = await Directory.systemTemp.createTemp('agy-verify-switch-');
      addTearDown(() => root.delete(recursive: true));
      final version = await Directory(p.join(root.path, '2.0.5')).create();
      await File(p.join(version.path, 'version.txt')).writeAsString('2.0.5');
      final original = await File(
        p.join(version.path, languageServerBinaryName()),
      ).writeAsString('original fixture');
      final backend = _StatusBackend();
      final controller = createHermeticController(
        backend: backend,
        managedBackendsDir: root.path,
      );
      addTearDown(controller.dispose);
      await controller.initialize();
      var signatureChecks = 0;
      controller.debugVerifyInstalledBackend = (path) async {
        expect(path, original.path);
        await verifyLanguageServerSignature(
          path,
          operatingSystem: 'windows',
          runCommand: (executable, arguments, {environment}) async {
            signatureChecks++;
            expect(environment?['AGY_VERIFY_PATH'], original.path);
            return ProcessResult(
              0,
              0,
              '{"status":"HashMismatch","subject":"O=Google LLC"}',
              '',
            );
          },
        );
      };

      await controller.switchBackendBinary(original.path);
      expect(signatureChecks, 1);
      expect(controller.settings.languageServerPath, isNull);
      expect(
        controller.lastError,
        contains('Authenticode signature is invalid'),
      );
      expect(
        controller.backendNeedsReinstall(
          controller.backendUpdateStatus.installedBackends.single,
        ),
        isTrue,
      );
      expect(await original.readAsString(), 'original fixture');
      expect(backend.startServerCalls, 0);
    },
  );

  test('the Windows platform verifier checks the original file', () async {
    final root = await Directory.systemTemp.createTemp('agy-windows-verify-');
    addTearDown(() => root.delete(recursive: true));
    final version = await Directory(p.join(root.path, _release.version))
        .create();
    await File(p.join(version.path, 'version.txt'))
        .writeAsString(_release.version);
    // Minimal PE headers for the verifier. They contain no executable code.
    final header = ByteData(88)
      ..setUint16(0, 0x4d5a)
      ..setUint32(60, 64, Endian.little)
      ..setUint32(64, 0x50450000)
      ..setUint16(
        68,
        Abi.current() == Abi.windowsArm64 ? 0xaa64 : 0x8664,
        Endian.little,
      );
    final original = await File(
      p.join(version.path, languageServerBinaryName()),
    ).writeAsBytes(header.buffer.asUint8List());
    final backend = _StatusBackend();
    final controller = _ReinstallController(backend: backend, root: root);
    addTearDown(controller.dispose);
    await controller.initialize();
    var checks = 0;
    controller.signatureCommandRunner = (_, arguments, {environment}) async {
      checks++;
      expect(arguments.join(' '), contains('Get-AuthenticodeSignature'));
      expect(environment?['AGY_VERIFY_PATH'], original.absolute.path);
      return ProcessResult(
        0,
        0,
        '{"status":"HashMismatch","subject":"O=Google LLC"}',
        '',
      );
    };

    await controller.switchBackendBinary(original.path);
    expect(checks, 1);
    expect(controller.lastError, contains('Authenticode signature is invalid'));
    expect(controller.settings.languageServerPath, isNull);
    expect(backend.startServerCalls, 0);
  }, skip: !Platform.isWindows ? 'Requires Windows Authenticode verifier path' : false);

  test(
    'reinstall keeps the prior installation until a new package verifies',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'agy-reinstall-check-',
      );
      addTearDown(() => root.delete(recursive: true));
      final version = await Directory(p.join(root.path, _release.version))
          .create();
      final neighbor = await Directory(p.join(root.path, '2.0.6')).create();
      final original = await File(
        p.join(version.path, languageServerBinaryName()),
      ).writeAsString('old fixture');
      final marker = await File(p.join(version.path, 'version.txt'))
          .writeAsString(_release.version);
      final notes = await File(p.join(version.path, 'notes.txt'))
          .writeAsString('user data');
      final neighborFile = await File(p.join(neighbor.path, 'version.txt'))
          .writeAsString('2.0.6');
      final backend = FakeNativeBackend(
        alphaState: 'patched',
        initialSettings: ClientSettings(
          autoStartServer: false,
          languageServerPath: original.path,
        ),
      );
      final controller = _ReinstallController(backend: backend, root: root);
      addTearDown(controller.dispose);
      await controller.initialize();
      controller.addRelease();

      final downloadStarted = Completer<void>();
      final badPackage = Completer<List<int>>();
      var requests = 0;
      final installing = HttpOverrides.runZoned(
        () => controller.reinstallBackendVersion(_release.version),
        createHttpClient: (_) => _PackageClient(() {
          requests++;
          downloadStarted.complete();
          return badPackage.future;
        }),
      );
      await downloadStarted.future.timeout(const Duration(seconds: 10));
      await controller.reinstallBackendVersion(_release.version);
      expect(controller.applyingBackendUpdate, isTrue);
      expect(requests, 1);
      expect(await original.readAsString(), 'old fixture');
      badPackage.complete(_package(ascii.encode('invalid fixture')));
      await installing;

      expect(
        controller.lastError,
        contains('Invalid language_server executable'),
      );
      expect(await original.readAsString(), 'old fixture');
      expect(await marker.readAsString(), _release.version);
      expect(await notes.readAsString(), 'user data');
      expect(await neighborFile.readAsString(), '2.0.6');

      final fresh = _linuxHeaderFixture();
      backend.alphaState = 'unpatched';
      await HttpOverrides.runZoned(
        () => controller.reinstallBackendVersion(_release.version),
        createHttpClient: (_) => _PackageClient(() async => _package(fresh)),
      );

      expect(controller.lastError, isNull);
      expect(controller.settings.languageServerPath, original.path);
      expect(backend.startServerCalls, 0);
      expect(await original.readAsBytes(), fresh);
      expect(await notes.readAsString(), 'user data');
      expect(await neighborFile.readAsString(), '2.0.6');
    },
    skip: !Platform.isLinux ? 'Requires Linux ELF executable fixture' : false,
  );

  for (final reinstall in [true, false]) {
    test(
      '${reinstall ? 'reinstall' : 'install'} rejects a changed prepared file before publishing',
      () async {
        final root = await Directory.systemTemp.createTemp(
          'agy-prepared-integrity-',
        );
        addTearDown(() => root.delete(recursive: true));
        final version = await Directory(p.join(root.path, _release.version))
            .create();
        final original = await File(
          p.join(version.path, languageServerBinaryName()),
        ).writeAsString('old fixture');
        await File(p.join(version.path, 'version.txt'))
            .writeAsString(_release.version);
        final fresh = _linuxHeaderFixture();
        var changed = false;
        await expectLater(
          HttpOverrides.runZoned(
            () => installLanguageServerVersion(
              _release,
              managedRootOverride: root,
              reinstallBinaryPath: reinstall ? original.path : null,
              onProgress: (stage, _) {
                if (!stage.startsWith('Publishing ')) return;
                final staging = root
                    .listSync()
                    .whereType<Directory>()
                    .singleWhere(
                      (dir) => p.basename(dir.path).startsWith('.agy-backend-'),
                    );
                final prepared = File(
                  p.join(
                    staging.path,
                    _release.version,
                    languageServerBinaryName(),
                  ),
                );
                prepared.writeAsBytesSync(List<int>.filled(fresh.length, 0));
                changed = true;
              },
            ),
            createHttpClient: (_) =>
                _PackageClient(() async => _package(fresh)),
          ),
          throwsA(
            isA<FileSystemException>().having(
              (error) => error.message,
              'message',
              'Prepared language_server changed before publishing',
            ),
          ),
        );
        expect(changed, isTrue);
        expect(await original.readAsString(), 'old fixture');
        expect(
          await File(p.join(version.path, 'version.txt')).readAsString(),
          _release.version,
        );
      },
      skip: !Platform.isLinux ? 'Requires Linux ELF executable fixture' : false,
      tags: const ['system'],
    );
  }

  test(
    'reinstall rejects substituted paths before loading a package',
    () async {
      final root = await Directory.systemTemp.createTemp('agy-reinstall-path-');
      addTearDown(() => root.delete(recursive: true));
      final external = await Directory(p.join(root.path, 'external')).create();
      final original = await File(
        p.join(external.path, languageServerBinaryName()),
      ).writeAsString('external fixture');
      await File(p.join(external.path, 'version.txt'))
          .writeAsString(_release.version);
      final managed = await Directory(p.join(root.path, 'managed')).create();
      final linkedVersion = await Link(p.join(managed.path, _release.version))
          .create(external.path);

      for (final (directory, path) in [
        (managed, original.path),
        (managed, p.join(linkedVersion.path, languageServerBinaryName())),
        (Directory(p.rootPrefix(root.path)), original.path),
      ]) {
        await expectLater(
          HttpOverrides.runZoned(
            () => installLanguageServerVersion(
              _release,
              managedRootOverride: directory,
              reinstallBinaryPath: path,
            ),
            createHttpClient: (_) =>
                throw StateError('Unexpected HTTP request'),
          ),
          throwsA(isA<FileSystemException>()),
        );
      }
      expect(await original.readAsString(), 'external fixture');
      expect(await linkedVersion.target(), external.path);
    },
    skip: Platform.isWindows ? 'Requires POSIX symlink semantics' : false,
    tags: const ['system'],
  );
}
