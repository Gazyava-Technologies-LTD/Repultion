import 'dart:io';

import 'package:agy_client/core/agy_controller.dart';
import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/app_updater.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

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
}) => HermeticTestController(
  backend: backend,
  geminiConfigFile: geminiConfigFile,
  managedBackendsDir: managedBackendsDir,
  quotaNow: quotaNow,
  appUpdater: appUpdater,
);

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
  }) : super(
         geminiConfigFile:
             geminiConfigFile?.path ?? p.join(_tempDir.path, 'gemini.json'),
         managedBackendsDir:
             managedBackendsDir ?? p.join(_tempDir.path, 'backends'),
       );

  final Directory _tempDir;

  static Directory _createTempDir() {
    final directory = Directory.systemTemp.createTempSync('agy-controller-');
    addTearDown(() => directory.deleteSync(recursive: true));
    return directory;
  }

  @override
  Map<String, String> get gitEnvironment => hermeticGitEnvironment;

  @override
  Future<void> initialize({String? dataDir}) =>
      super.initialize(dataDir: dataDir ?? _tempDir.path);
}
