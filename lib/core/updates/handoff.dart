import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../diag_reporter.dart';

import 'installation.dart';
import 'releases.dart';

Future<void> deleteUpdateDirectory(Directory? dir) async {
  if (dir == null) return;
  try {
    if (await dir.exists()) await dir.delete(recursive: true);
  } catch (e, st) {
    reportCaughtError('APP_UPDATER_DELETE_DIR', e, st, 'DEBUG');
  }
}

const Duration kAppUpdateHelperStartTimeout = Duration(seconds: 5);

/// Starts a platform installer only after the caller has verified the asset.
class AppUpdateHandoff {
  AppUpdateHandoff({
    required this._operatingSystem,
    required this._executablePath,
    required this._environment,
    required this._processRunner,
    required this._processStarter,
    required this._beforeRestart,
    required this._exitProcess,
    required this._isOstreeSystem,
    required this._dataDir,
    required this._tempDir,
    required this._openReleasePage,
    this._helperStartTimeout = kAppUpdateHelperStartTimeout,
  });

  final String _operatingSystem;
  final String? _executablePath;
  final Map<String, String>? _environment;
  final ProcessRunnerFn _processRunner;
  final ProcessStarterFn _processStarter;
  final Future<void> Function()? _beforeRestart;
  final Future<void> Function() _exitProcess;
  final bool Function() _isOstreeSystem;
  final Future<Directory> Function() _dataDir;
  final Future<Directory> Function() _tempDir;
  final Future<bool> Function() _openReleasePage;
  final Duration _helperStartTimeout;

  static String resolveWindowsPowerShellPath(Map<String, String> environment) {
    final rawRoot = environment['SystemRoot']?.trim();
    final systemRoot = (rawRoot == null || rawRoot.isEmpty)
        ? r'C:\Windows'
        : rawRoot;
    return p.windows.join(
      systemRoot,
      r'System32\WindowsPowerShell\v1.0\powershell.exe',
    );
  }

  Future<String> _resultFilePath() async =>
      p.join((await _dataDir()).path, kAppUpdateLastResultFileName);

  String get _effectiveExecutablePath =>
      _executablePath ?? Platform.resolvedExecutable;

  Map<String, String> get _effectiveEnvironment =>
      _environment ?? Platform.environment;

  /// Sanitizes an untrusted asset filename, stripping any path segments or
  /// traversal markers (`..`) and non-filename characters.
  static String sanitizeUpdateFilename(String name) {
    final normalized = name.replaceAll('\\', '/');
    final base = p.posix.basename(normalized).trim();
    final cleaned = base.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    if (cleaned.isEmpty || cleaned == '.' || cleaned == '..') {
      return 'repultion-update';
    }
    return cleaned;
  }

  Future<void> _deleteQuietly(File? file) async {
    if (file == null) return;
    try {
      if (await file.exists()) await file.delete();
    } catch (e, st) {
      reportCaughtError('APP_UPDATER_DELETE', e, st, 'DEBUG');
    }
  }

  Future<bool> applyVerifiedAsset(
    File assetFile, {
    required Directory downloadDir,
    required AppUpdateAsset asset,
    String targetVersion = '',
  }) async {
    final lowerName = asset.name.toLowerCase();

    if (_operatingSystem == 'windows') {
      if (lowerName.endsWith('-setup.exe') || lowerName.endsWith('.exe')) {
        return _applyWindowsSetup(
          assetFile,
          downloadDir: downloadDir,
          targetVersion: targetVersion,
        );
      }
      if (lowerName.endsWith('.zip')) {
        return _applyWindowsPortableZip(
          assetFile,
          downloadDir: downloadDir,
          targetVersion: targetVersion,
        );
      }
      throw StateError('Unsupported Windows update asset: ${asset.name}');
    }

    if (_operatingSystem == 'linux') {
      if (lowerName.endsWith('.appimage')) {
        return _applyLinuxAppImage(
          assetFile,
          asset.name,
          downloadDir: downloadDir,
          targetVersion: targetVersion,
        );
      }
      if (lowerName.endsWith('.deb') || lowerName.endsWith('.rpm')) {
        return _applyLinuxPackage(
          assetFile,
          asset.name,
          downloadDir: downloadDir,
        );
      }
      if (lowerName.endsWith('.tar.gz')) {
        return _applyLinuxPortableTarball(
          assetFile,
          downloadDir: downloadDir,
          targetVersion: targetVersion,
        );
      }
      throw StateError('Unsupported Linux update asset: ${asset.name}');
    }

    await _openReleasePage();
    return false;
  }

  Future<bool> _applyWindowsSetup(
    File setupFile, {
    required Directory downloadDir,
    required String targetVersion,
  }) async {
    final exePath = _effectiveExecutablePath;
    final installDir = p.windows.dirname(exePath);
    final resultFilePath = await _resultFilePath();
    final scriptFile = File(p.join(downloadDir.path, 'setup_update.ps1'));
    // UTF-8 BOM ensures Windows PowerShell 5.1 reads non-ASCII paths properly.
    await scriptFile.writeAsString(
      '\u{FEFF}${buildWindowsSetupUpdaterScript()}',
      flush: true,
    );

    final powershellExe = resolveWindowsPowerShellPath(_effectiveEnvironment);
    await _ensureNoStaleMarker(downloadDir);
    // ProcessStartMode.normal ensures Windows PowerShell actually executes
    // (detached mode breaks script execution in Windows Sandbox environments).
    final proc = await _startWindowsHelper(powershellExe, [
      '-NoProfile',
      '-ExecutionPolicy',
      'Bypass',
      '-WindowStyle',
      'Hidden',
      '-File',
      scriptFile.path,
      '-InstallerPath',
      setupFile.path,
      '-InstallDir',
      installDir,
      '-AppExecutable',
      exePath,
      '-ParentPid',
      '$pid',
      '-CleanupDir',
      downloadDir.path,
      '-ResultFile',
      resultFilePath,
      '-Version',
      targetVersion,
    ]);
    _drainProcessStreams(proc);
    await _waitForHelperStarted(
      downloadDir,
      proc,
      isWindows: true,
      trackExitCode: true,
    );
    await _beforeRestart?.call();
    await _exitProcess();
    return true;
  }

  Future<bool> _applyWindowsPortableZip(
    File zipFile, {
    required Directory downloadDir,
    required String targetVersion,
  }) async {
    final exePath = _effectiveExecutablePath;
    final installDir = p.windows.dirname(exePath);
    final extractDir = Directory(p.join(downloadDir.path, 'extracted'));
    await extractDir.create(recursive: true);

    final extractScript = File(p.join(downloadDir.path, 'extract_archive.ps1'));
    await extractScript.writeAsString(
      '\u{FEFF}${buildWindowsExtractZipScript()}',
      flush: true,
    );

    final powershellExe = resolveWindowsPowerShellPath(_effectiveEnvironment);
    final res = await _processRunner(powershellExe, [
      '-NoProfile',
      '-ExecutionPolicy',
      'Bypass',
      '-File',
      extractScript.path,
      '-ZipPath',
      zipFile.path,
      '-DestinationPath',
      extractDir.path,
    ]);
    if (res.exitCode != 0) {
      final msg = '${res.stderr}'.trim();
      throw StateError(
        msg.isEmpty ? 'Failed to extract Windows update archive.' : msg,
      );
    }

    final payloadRoot = findExtractedPayloadRoot(extractDir, 'repultion.exe');
    if (payloadRoot == null) {
      throw StateError('Update archive does not contain repultion.exe.');
    }

    final resultFilePath = await _resultFilePath();
    final scriptFile = File(p.join(downloadDir.path, 'apply_portable.ps1'));
    await scriptFile.writeAsString(
      '\u{FEFF}${buildWindowsPortableUpdaterScript()}',
      flush: true,
    );

    await _ensureNoStaleMarker(downloadDir);
    final proc = await _startWindowsHelper(powershellExe, [
      '-NoProfile',
      '-ExecutionPolicy',
      'Bypass',
      '-WindowStyle',
      'Hidden',
      '-File',
      scriptFile.path,
      '-StagedDir',
      payloadRoot,
      '-InstallDir',
      installDir,
      '-AppExecutable',
      exePath,
      '-ParentPid',
      '$pid',
      '-WorkDir',
      downloadDir.path,
      '-ResultFile',
      resultFilePath,
      '-Version',
      targetVersion,
    ]);
    _drainProcessStreams(proc);
    await _waitForHelperStarted(
      downloadDir,
      proc,
      isWindows: true,
      trackExitCode: true,
    );
    await _beforeRestart?.call();
    await _exitProcess();
    return true;
  }

  Future<bool> _applyLinuxPortableTarball(
    File archiveFile, {
    required Directory downloadDir,
    required String targetVersion,
  }) async {
    final exePath = _effectiveExecutablePath;
    final installDir = p.posix.dirname(exePath);
    final stagingDir = await (await _tempDir()).createTemp(
      '${kRepultionOtaTempPrefix}linux_',
    );
    File? scriptFile;
    try {
      final res = await _processRunner('tar', [
        '-xzf',
        archiveFile.path,
        '-C',
        stagingDir.path,
      ]);
      if (res.exitCode != 0) {
        final msg = '${res.stderr}'.trim();
        throw StateError(
          msg.isEmpty ? 'Failed to extract Linux update archive.' : msg,
        );
      }

      final payloadRoot = findExtractedPayloadRoot(stagingDir, 'repultion');
      if (payloadRoot == null) {
        throw StateError('Update archive does not contain repultion.');
      }

      final resultFilePath = await _resultFilePath();
      scriptFile = await _writePosixUpdaterScript(
        buildLinuxPortableUpdaterScript(),
      );
      await _ensureNoStaleMarker(scriptFile.parent);
      final proc = await _startPosixUpdaterScript(scriptFile, [
        payloadRoot,
        installDir,
        exePath,
        stagingDir.path,
        downloadDir.path,
        resultFilePath,
        targetVersion,
      ]);
      await _waitForHelperStarted(
        scriptFile.parent,
        proc,
        isWindows: false,
        trackExitCode: false,
      );
      await _beforeRestart?.call();
      await _exitProcess();
      return true;
    } catch (_) {
      await deleteUpdateDirectory(stagingDir);
      await deleteUpdateDirectory(scriptFile?.parent);
      rethrow;
    }
  }

  Future<bool> _applyLinuxAppImage(
    File newImage,
    String assetName, {
    required Directory downloadDir,
    required String targetVersion,
  }) async {
    final target = (_effectiveEnvironment['APPIMAGE'] ?? '').trim();
    final appDir = (_effectiveEnvironment['APPDIR'] ?? '').trim();
    final insideAppDir = isExecutableInsideAppDir(
      _effectiveExecutablePath,
      appDir,
    );
    if (target.isNotEmpty &&
        insideAppDir &&
        await File(target).exists() &&
        await probeWritableDir(p.posix.dirname(target))) {
      File? scriptFile;
      try {
        final resultFilePath = await _resultFilePath();
        scriptFile = await _writePosixUpdaterScript(
          buildLinuxAppImageUpdaterScript(),
        );
        await _ensureNoStaleMarker(scriptFile.parent);
        final proc = await _startPosixUpdaterScript(scriptFile, [
          newImage.path,
          target,
          downloadDir.path,
          resultFilePath,
          targetVersion,
        ]);
        await _waitForHelperStarted(
          scriptFile.parent,
          proc,
          isWindows: false,
          trackExitCode: false,
        );
        await _beforeRestart?.call();
        await _exitProcess();
        return true;
      } catch (_) {
        await deleteUpdateDirectory(scriptFile?.parent);
        rethrow;
      }
    }

    final saved = await _saveToLinuxDownloads(
      newImage,
      assetName,
      executable: true,
    );
    if (!insideAppDir) {
      throw StateError(
        'Running executable is outside APPDIR; refusing to overwrite AppImage. '
        'Saved new AppImage to $saved.',
      );
    }
    throw StateError(
      'Current AppImage path is not writable. Saved new AppImage to $saved.',
    );
  }

  Future<bool> _applyLinuxPackage(
    File packageFile,
    String assetName, {
    required Directory downloadDir,
  }) async {
    final isRpm = assetName.toLowerCase().endsWith('.rpm');
    if (isRpm && _isOstreeSystem()) {
      final saved = await _saveToLinuxDownloads(packageFile, assetName);
      throw StateError(
        'This immutable ostree system installs packages with rpm-ostree. '
        'Saved package to $saved.',
      );
    }

    final args = isRpm
        ? ['rpm', '-U', '--nosignature', packageFile.path]
        : ['apt-get', 'install', '-y', packageFile.path];
    final ProcessResult res;
    try {
      res = await _processRunner('pkexec', args);
    } on ProcessException {
      final saved = await _saveToLinuxDownloads(packageFile, assetName);
      throw StateError('pkexec is not available. Saved package to $saved.');
    }

    if (res.exitCode == 126) {
      // Polkit authentication cancelled by user.
      return false;
    }
    if (res.exitCode != 0) {
      final detail = '${res.stderr}'.trim();
      throw StateError(
        detail.isEmpty
            ? 'Package installation failed (exit ${res.exitCode}).'
            : detail,
      );
    }

    await deleteUpdateDirectory(downloadDir);
    File? scriptFile;
    try {
      scriptFile = await _writePosixUpdaterScript(buildLinuxRelaunchScript());
      await _ensureNoStaleMarker(scriptFile.parent);
      final proc = await _startPosixUpdaterScript(scriptFile, [
        _effectiveExecutablePath,
      ]);
      await _waitForHelperStarted(
        scriptFile.parent,
        proc,
        isWindows: false,
        trackExitCode: false,
      );
      await _beforeRestart?.call();
      await _exitProcess();
      return true;
    } catch (_) {
      await deleteUpdateDirectory(scriptFile?.parent);
      rethrow;
    }
  }

  Future<String> _saveToLinuxDownloads(
    File source,
    String fileName, {
    bool executable = false,
  }) async {
    var targetDir = _effectiveEnvironment['HOME'] ?? (await _tempDir()).path;
    try {
      final res = await _processRunner('xdg-user-dir', ['DOWNLOAD']);
      final resolved = '${res.stdout}'.trim();
      if (res.exitCode == 0 &&
          resolved.isNotEmpty &&
          await Directory(resolved).exists()) {
        targetDir = resolved;
      }
    } catch (e, st) {
      reportCaughtError('APP_UPDATER_XDG', e, st, 'DEBUG');
    }
    final safeName = sanitizeUpdateFilename(
      fileName.trim().isEmpty ? p.basename(source.path) : fileName,
    );
    final destPath = p.join(targetDir, safeName);
    await source.copy(destPath);
    await _deleteQuietly(source);
    if (executable) {
      try {
        await _processRunner('chmod', ['+x', destPath]);
      } catch (e, st) {
        reportCaughtError('APP_UPDATER_CHMOD', e, st, 'DEBUG');
      }
    }
    return destPath;
  }

  Future<File> _writePosixUpdaterScript(String scriptContent) async {
    final dir = await (await _tempDir()).createTemp(
      '${kRepultionOtaTempPrefix}sh_',
    );
    final scriptFile = File(p.join(dir.path, 'apply.sh'));
    await scriptFile.writeAsString(scriptContent, flush: true);
    return scriptFile;
  }

  Future<Process> _startWindowsHelper(
    String powershellExe,
    List<String> args,
  ) async {
    try {
      return await _processStarter(
        powershellExe,
        args,
        mode: ProcessStartMode.normal,
      );
    } on ProcessException catch (e) {
      throw StateError(
        'Failed to start update helper ($powershellExe): ${e.message}. '
        'The application was not closed.',
      );
    }
  }

  Future<Process> _startPosixUpdaterScript(
    File scriptFile,
    List<String> args,
  ) async {
    final shArgs = [scriptFile.path, '$pid', ...args];
    try {
      return await _processStarter('setsid', [
        'sh',
        ...shArgs,
      ], mode: ProcessStartMode.detached);
    } on ProcessException catch (e, st) {
      reportCaughtError('APP_UPDATER_SETSID', e, st, 'DEBUG');
      try {
        return await _processStarter(
          'sh',
          shArgs,
          mode: ProcessStartMode.detached,
        );
      } on ProcessException catch (shErr) {
        throw StateError(
          'Failed to start update helper (sh): ${shErr.message}. '
          'The application was not closed.',
        );
      }
    }
  }

  Future<void> _ensureNoStaleMarker(Directory workDir) async {
    final markerPath = p.join(workDir.path, 'started');
    final type = await FileSystemEntity.type(markerPath, followLinks: false);
    if (type != FileSystemEntityType.notFound) {
      throw StateError(
        'Update staging directory unexpectedly contains a started marker.',
      );
    }
  }

  Future<void> _waitForHelperStarted(
    Directory workDir,
    Process proc, {
    required bool isWindows,
    required bool trackExitCode,
  }) async {
    final markerPath = p.join(workDir.path, 'started');
    int? exitedCode;
    // Accessing proc.exitCode on ProcessStartMode.detached throws synchronously.
    if (trackExitCode) {
      unawaited(
        proc.exitCode.then<void>(
          (code) => exitedCode = code,
          onError: (Object e, StackTrace st) {
            reportCaughtError('APP_UPDATER_HELPER_EXIT', e, st, 'DEBUG');
            exitedCode = -1;
          },
        ),
      );
    }

    Future<bool> hasMarkerFile() async =>
        await FileSystemEntity.type(markerPath, followLinks: false) ==
        FileSystemEntityType.file;

    final hint = isWindows
        ? ' If PowerShell ExecutionPolicy (such as AllSigned) or AppLocker '
              'blocked the script, update manually from the release page.'
        : ' The application was not closed.';
    final timeoutLabel = _helperStartTimeout.inMilliseconds % 1000 == 0
        ? '${_helperStartTimeout.inSeconds}s'
        : '${_helperStartTimeout.inMilliseconds}ms';
    final stopwatch = Stopwatch()..start();

    while (true) {
      if (await hasMarkerFile()) return;
      final code = exitedCode;
      if (code != null && code != 0) {
        // Re-check marker once more in case the helper created it right before exiting.
        if (await hasMarkerFile()) return;
        throw StateError(
          'Update helper exited before starting (code $code).$hint',
        );
      }
      final remaining = _helperStartTimeout - stopwatch.elapsed;
      if (remaining <= Duration.zero) {
        if (await hasMarkerFile()) return;
        if (exitedCode == null) {
          try {
            proc.kill();
          } catch (e, st) {
            reportCaughtError('APP_UPDATER_HELPER_KILL', e, st, 'DEBUG');
          }
        }
        throw StateError(
          'Update helper did not confirm startup within $timeoutLabel.$hint',
        );
      }
      const poll = Duration(milliseconds: 25);
      await Future<void>.delayed(remaining < poll ? remaining : poll);
    }
  }

  void _drainProcessStreams(Process proc) {
    unawaited(
      proc.stdout.drain<void>().catchError((Object e, StackTrace st) {
        reportCaughtError('APP_UPDATER_STDOUT', e, st, 'DEBUG');
      }),
    );
    unawaited(
      proc.stderr.drain<void>().catchError((Object e, StackTrace st) {
        reportCaughtError('APP_UPDATER_STDERR', e, st, 'DEBUG');
      }),
    );
  }
}
