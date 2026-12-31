import 'dart:async';
import 'dart:io';

import 'package:agy_client/core/agy_controller.dart';
import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/app_updater.dart';
import 'package:agy_client/core/updates/backend.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

Future<void> pumpUntil(
  bool Function() cond, {
  Duration budget = const Duration(seconds: 10),
}) async {
  final stopwatch = Stopwatch()..start();
  while (!cond()) {
    if (stopwatch.elapsed >= budget) {
      throw TimeoutException(
        'Condition was not met within ${budget.inMilliseconds}ms',
        budget,
      );
    }
    await Future<void>.delayed(Duration.zero);
  }
}

Future<void> pumpWidgetUntil(
  WidgetTester tester,
  bool Function() cond, {
  Duration budget = const Duration(seconds: 10),
  Duration step = const Duration(milliseconds: 10),
}) async {
  final stopwatch = Stopwatch()..start();
  while (!cond()) {
    if (stopwatch.elapsed >= budget) {
      throw TimeoutException(
        'Widget condition was not met within ${budget.inMilliseconds}ms',
        budget,
      );
    }
    await tester.runAsync(() => Future<void>.delayed(step));
    await tester.pump(Duration.zero);
  }
}

Future<void> pumpUntilRunning(
  WidgetTester tester,
  AgyController controller, {
  bool Function()? isReady,
  Duration budget = const Duration(seconds: 10),
  Duration step = const Duration(milliseconds: 10),
}) async {
  final ready = isReady ?? () => controller.serverStatus.isRunning;
  var elapsed = Duration.zero;
  while (!ready()) {
    if (elapsed >= budget) {
      throw TimeoutException(
        'Server did not reach running within ${budget.inMilliseconds}ms',
        budget,
      );
    }
    await tester.pump(step);
    elapsed += step;
  }
}

const hermeticGitEnvironment = {
  'GIT_CONFIG_GLOBAL': '/dev/null',
  'GIT_CONFIG_NOSYSTEM': '1',
};

AgyController createTestController() => createHermeticController();

AgyController createHermeticController({
  AgyCoreBackend? backend,
  File? geminiConfigFile,
  String? managedBackendsDir,
  DateTime Function()? quotaNow,
  AppUpdateController? appUpdater,
  Future<Map<String, dynamic>> Function()? readAlphaGateState,
}) => HermeticTestController(
  backend: backend,
  geminiConfigFile: geminiConfigFile,
  managedBackendsDir: managedBackendsDir,
  quotaNow: quotaNow,
  appUpdater: appUpdater,
  readAlphaGateState: readAlphaGateState,
);

Future<void> deleteTempDirWithRetry(
  Directory directory, {
  int maxAttempts = 6,
}) async {
  for (var attempt = 1; ; attempt++) {
    try {
      if (directory.existsSync()) {
        directory.deleteSync(recursive: true);
      }
      return;
    } on FileSystemException catch (error) {
      final code = error.osError?.errorCode;
      final retryable =
          Platform.isWindows && (code == 32 || code == 5);
      if (!retryable || attempt >= maxAttempts) rethrow;
      await Future<void>.delayed(Duration(milliseconds: 50 * attempt));
    }
  }
}

class HermeticTestController extends AgyController {
  HermeticTestController({
    AgyCoreBackend? backend,
    File? geminiConfigFile,
    String? managedBackendsDir,
    bool watchSettings = false,
    DateTime Function()? quotaNow,
    Duration? quotaRefreshInterval,
    File? quotaCacheFile,
    AppUpdateController? appUpdater,
    Future<Map<String, dynamic>> Function()? readAlphaGateState,
  }) : this._(
         _createTempDir(),
         backend: backend ?? MockAgyCoreBackend(),
         geminiConfigFile: geminiConfigFile,
         managedBackendsDir: managedBackendsDir,
         watchSettings: watchSettings,
         quotaNow: quotaNow,
         quotaRefreshInterval: quotaRefreshInterval,
         quotaCacheFile: quotaCacheFile,
         appUpdater: appUpdater,
         readAlphaGateState: readAlphaGateState,
       );

  HermeticTestController._(
    this._tempDir, {
    required super.backend,
    required File? geminiConfigFile,
    required String? managedBackendsDir,
    required super.watchSettings,
    required super.quotaNow,
    required super.quotaRefreshInterval,
    required super.quotaCacheFile,
    required super.appUpdater,
    required Future<Map<String, dynamic>> Function()? readAlphaGateState,
  }) : super(
         readAlphaGateState:
             readAlphaGateState ?? () async => backend.getAlphaGateState(),
         readLocalBackends: (active, discovered, root) async =>
             readLocalBackendFiles(active, discovered, root),
         geminiConfigFile:
             geminiConfigFile?.path ?? p.join(_tempDir.path, 'gemini.json'),
         managedBackendsDir:
             managedBackendsDir ?? p.join(_tempDir.path, 'backends'),
       );

  final Directory _tempDir;

  static Directory _createTempDir() {
    final directory = Directory.systemTemp.createTempSync('agy-controller-');
    addTearDown(() => deleteTempDirWithRetry(directory));
    return directory;
  }

  @override
  Map<String, String> get gitEnvironment => hermeticGitEnvironment;

  // Use an empty WSL fixture on every host.
  @override
  Future<void> refreshWslDistros() async {}

  @override
  Future<void> initialize({String? dataDir}) =>
      super.initialize(dataDir: dataDir ?? _tempDir.path);
}
