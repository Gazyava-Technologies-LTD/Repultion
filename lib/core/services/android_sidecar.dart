import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../diag_reporter.dart';

typedef SidecarProcessStarter = Future<Process> Function(
  String executable,
  List<String> arguments, {
  String? workingDirectory,
  Map<String, String>? environment,
  ProcessStartMode mode,
  bool runInShell,
});

class SidecarProcessResult {
  const SidecarProcessResult({
    required this.exitCode,
    required this.stdout,
    required this.stderr,
    this.stdoutBytes,
    this.timedOut = false,
    this.cancelled = false,
  });

  final int exitCode;
  final String stdout;
  final String stderr;
  final Uint8List? stdoutBytes;
  final bool timedOut;
  final bool cancelled;
}

class ProcessRunner {
  ProcessRunner({
    SidecarProcessStarter? startProcess,
    this._environment,
    this._isWindows,
    this._currentDirectory,
    this._fileExists,
    this.lookupTimeout = const Duration(seconds: 5),
    this.commandTimeout = const Duration(seconds: 15),
    this.renderTimeout = const Duration(seconds: 30),
  }) : _startProcess = startProcess ?? _defaultStart;

  final SidecarProcessStarter _startProcess;
  final Map<String, String>? _environment;
  final bool? _isWindows;
  final String Function()? _currentDirectory;
  final Future<bool> Function(String path)? _fileExists;
  final Duration lookupTimeout;
  final Duration commandTimeout;
  final Duration renderTimeout;

  final Set<void Function()> _activeStops = {};

  Map<String, String> get environment => _environment ?? Platform.environment;
  bool get isWindows => _isWindows ?? Platform.isWindows;
  String get currentDirectory =>
      _currentDirectory?.call() ?? Directory.current.path;

  Future<bool> fileExists(String path) =>
      _fileExists?.call(path) ?? File(path).exists();

  static Future<Process> _defaultStart(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
    Map<String, String>? environment,
    ProcessStartMode mode = ProcessStartMode.normal,
    bool runInShell = false,
  }) => Process.start(
    executable,
    arguments,
    workingDirectory: workingDirectory,
    environment: environment,
    mode: mode,
    runInShell: runInShell,
  );

  Map<String, String>? _safeEnvironment(Map<String, String>? extra) =>
      isWindows
      ? <String, String>{
          ...?extra,
          'NoDefaultCurrentDirectoryInExePath': '1',
        }
      : extra;

  /// Resolves an Android CLI tool (`adb`, `emulator`, or `android`) to an
  /// absolute path from `ANDROID_HOME`/`ANDROID_SDK_ROOT` or `where`/`which`,
  /// avoiding bare executable names and Windows current-directory resolution.
  Future<String?> resolveTool(
    String toolName, {
    bool Function()? isCancelled,
  }) async {
    final trimmed = toolName.trim();
    if (trimmed.isEmpty || isCancelled?.call() == true) return null;
    final pathCtx = isWindows ? p.windows : p.posix;
    final sdkCandidates = switch (trimmed) {
      'adb' => isWindows ? const ['platform-tools/adb.exe'] : const ['platform-tools/adb'],
      'emulator' =>
        isWindows ? const ['emulator/emulator.exe'] : const ['emulator/emulator'],
      'android' =>
        isWindows
            ? const [
                'cmdline-tools/latest/bin/android.exe',
                'cmdline-tools/latest/bin/android.bat',
              ]
            : const ['cmdline-tools/latest/bin/android'],
      _ => const <String>[],
    };

    for (final sdkVar in const ['ANDROID_HOME', 'ANDROID_SDK_ROOT']) {
      final sdkRoot = environment[sdkVar]?.trim() ?? '';
      if (sdkRoot.isEmpty || !pathCtx.isAbsolute(sdkRoot)) continue;
      for (final rel in sdkCandidates) {
        if (isCancelled?.call() == true) return null;
        final full = pathCtx.normalize(
          pathCtx.joinAll([sdkRoot, ...rel.split('/')]),
        );
        if (await fileExists(full)) return full;
      }
    }

    if (isCancelled?.call() == true) return null;
    final String lookupExec;
    if (isWindows) {
      final sysRoot = (environment['SystemRoot'] ?? environment['WINDIR'] ?? '')
          .trim();
      if (sysRoot.isEmpty || !pathCtx.isAbsolute(sysRoot)) {
        return null;
      }
      lookupExec = pathCtx.join(sysRoot, 'System32', 'where.exe');
    } else {
      lookupExec = 'which';
    }

    try {
      final res = await run(
        lookupExec,
        [trimmed],
        timeout: lookupTimeout,
        isCancelled: isCancelled,
      );
      if (res.exitCode != 0 || res.timedOut || res.cancelled) return null;
      final cwd = currentDirectory.trim();
      for (final rawLine in res.stdout.split(RegExp(r'\r?\n'))) {
        final candidate = rawLine.trim();
        if (candidate.isEmpty || !pathCtx.isAbsolute(candidate)) continue;
        if (isWindows &&
            cwd.isNotEmpty &&
            pathCtx.isAbsolute(cwd) &&
            pathCtx.equals(pathCtx.dirname(candidate), cwd)) {
          continue;
        }
        return pathCtx.normalize(candidate);
      }
    } catch (e) {
      reportCaughtError('SIDECAR_TOOL_LOOKUP', e, null, 'DEBUG');
    }
    return null;
  }

  Future<Process> start(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
    Map<String, String>? environment,
    ProcessStartMode mode = ProcessStartMode.normal,
    bool runInShell = false,
  }) => _startProcess(
    executable,
    arguments,
    workingDirectory: workingDirectory,
    environment: _safeEnvironment(environment),
    mode: mode,
    runInShell: runInShell,
  );

  Future<SidecarProcessResult> run(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
    Map<String, String>? environment,
    bool binaryStdout = false,
    Duration? timeout,
    bool Function()? isCancelled,
  }) async {
    final effectiveTimeout = timeout ?? commandTimeout;
    final timeoutResult = SidecarProcessResult(
      exitCode: -1,
      stdout: '',
      stderr: '$executable timed out',
      timedOut: true,
    );
    const cancelledResult = SidecarProcessResult(
      exitCode: -1,
      stdout: '',
      stderr: 'cancelled',
      cancelled: true,
    );
    if (isCancelled?.call() == true) return cancelledResult;

    var expired = false;
    void Function()? stopProcess;

    Future<SidecarProcessResult> execute() async {
      final process = await _startProcess(
        executable,
        arguments,
        workingDirectory: workingDirectory,
        environment: _safeEnvironment(environment),
        mode: ProcessStartMode.normal,
        runInShell: false,
      );
      final stdoutBytesIter = binaryStdout
          ? StreamIterator<List<int>>(process.stdout)
          : null;
      final stdoutTextIter = binaryStdout
          ? null
          : StreamIterator<String>(
              process.stdout.transform(const Utf8Decoder(allowMalformed: true)),
            );
      final stderrIter = StreamIterator<String>(
        process.stderr.transform(const Utf8Decoder(allowMalformed: true)),
      );
      var stopped = false;
      void stop() {
        if (stopped) return;
        stopped = true;
        process.kill(ProcessSignal.sigkill);
        if (stdoutBytesIter != null) unawaited(stdoutBytesIter.cancel());
        if (stdoutTextIter != null) unawaited(stdoutTextIter.cancel());
        unawaited(stderrIter.cancel());
      }

      stopProcess = stop;
      _activeStops.add(stop);
      if (expired || isCancelled?.call() == true) {
        stop();
        _activeStops.remove(stop);
        return expired ? timeoutResult : cancelledResult;
      }
      try {
        final exitFuture = process.exitCode;
        final errFuture = _readText(stderrIter);
        if (binaryStdout) {
          final bytesFuture = _readBytes(stdoutBytesIter!);
          final (code, outBytes, err) = await (
            exitFuture,
            bytesFuture,
            errFuture,
          ).wait;
          return SidecarProcessResult(
            exitCode: code,
            stdout: '',
            stdoutBytes: outBytes,
            stderr: err,
          );
        }
        final outFuture = _readText(stdoutTextIter!);
        final (code, out, err) = await (exitFuture, outFuture, errFuture).wait;
        return SidecarProcessResult(
          exitCode: code,
          stdout: out,
          stderr: err,
        );
      } finally {
        stopProcess = null;
        _activeStops.remove(stop);
      }
    }

    return execute().timeout(
      effectiveTimeout,
      onTimeout: () {
        expired = true;
        stopProcess?.call();
        return timeoutResult;
      },
    );
  }

  /// Terminates all active non-detached processes and cancels their output pipes.
  void cancelActive() {
    for (final stop in List<void Function()>.of(_activeStops)) {
      stop();
    }
    _activeStops.clear();
  }
}

Future<String> _readText(StreamIterator<String> chunks) async {
  final output = StringBuffer();
  while (await chunks.moveNext()) {
    output.write(chunks.current);
  }
  return output.toString();
}

Future<Uint8List> _readBytes(StreamIterator<List<int>> chunks) async {
  final builder = BytesBuilder(copy: false);
  while (await chunks.moveNext()) {
    builder.add(chunks.current);
  }
  return builder.takeBytes();
}

List<({String serial, String state, String model})> parseAdbDevices(
  String stdout,
) {
  final devices = <({String serial, String state, String model})>[];
  final modelRe = RegExp(r'model:(\S+)');
  final wsRe = RegExp(r'\s+');
  for (final rawLine in stdout.split(RegExp(r'\r?\n')).skip(1)) {
    final trimmed = rawLine.trim();
    if (trimmed.isEmpty ||
        trimmed.startsWith('*') ||
        trimmed.startsWith('List of devices')) {
      continue;
    }
    final parts = trimmed.split(wsRe);
    if (parts.length >= 2) {
      final serial = parts[0];
      final state = parts[1];
      devices.add((
        serial: serial,
        state: state,
        model: modelRe.firstMatch(trimmed)?.group(1) ?? serial,
      ));
    }
  }
  return devices;
}

final _avdLogLineRe = RegExp(
  r'^(INFO|WARNING|ERROR|DEBUG)\b',
  caseSensitive: false,
);

List<String> parseAvdList(String stdout) {
  final avds = <String>[];
  for (final rawLine in stdout.split(RegExp(r'\r?\n'))) {
    final name = rawLine.trim();
    if (name.isEmpty || name.contains('|') || _avdLogLineRe.hasMatch(name)) {
      continue;
    }
    avds.add(name);
  }
  return avds;
}

const int kComposePreviewMaxFiles = 2000;
const int kComposePreviewMaxResults = 40;
const Set<String> _kSkippedPreviewDirs = {'node_modules', 'build'};

bool isSkippedComposePreviewDir(String name) =>
    name.startsWith('.') || _kSkippedPreviewDirs.contains(name);

Future<List<({String filePath, String fnName})>> scanComposePreviewsInIsolate(
  String rootPath, {
  int maxFiles = kComposePreviewMaxFiles,
  int maxResults = kComposePreviewMaxResults,
  void Function(String error)? onError,
}) async {
  final result = await Isolate.run(
    () => _scanComposePreviewsSync(
      rootPath,
      maxFiles: maxFiles,
      maxResults: maxResults,
    ),
  );
  if (onError != null) {
    for (final err in result.errors) {
      onError(err);
    }
  }
  return result.previews;
}

({List<({String filePath, String fnName})> previews, List<String> errors})
_scanComposePreviewsSync(
  String rootPath, {
  required int maxFiles,
  required int maxResults,
}) {
  final root = Directory(rootPath);
  if (!root.existsSync()) {
    return (previews: const [], errors: const []);
  }
  final found = <({String filePath, String fnName})>[];
  final errors = <String>[];
  final previewRe = RegExp(
    r'@Preview[\s\S]{0,180}?fun\s+([A-Za-z_][A-Za-z0-9_]*)',
  );
  final stack = <Directory>[root];
  var scannedFiles = 0;

  while (stack.isNotEmpty &&
      scannedFiles < maxFiles &&
      found.length < maxResults) {
    final current = stack.removeLast();
    List<FileSystemEntity> entries;
    try {
      entries = current.listSync(followLinks: false)
        ..sort((a, b) => a.path.compareTo(b.path));
    } on FileSystemException catch (e) {
      errors.add('$e');
      continue;
    }
    for (final entity in entries) {
      if (scannedFiles >= maxFiles || found.length >= maxResults) break;
      final name = p.basename(entity.path);
      if (entity is Directory) {
        if (isSkippedComposePreviewDir(name)) continue;
        stack.add(entity);
      } else if (entity is File) {
        scannedFiles++;
        if (!name.toLowerCase().endsWith('.kt')) continue;
        try {
          final text = entity.readAsStringSync();
          if (!text.contains('@Preview')) continue;
          for (final m in previewRe.allMatches(text)) {
            if (found.length >= maxResults) break;
            found.add((filePath: entity.path, fnName: m.group(1)!));
          }
        } on FileSystemException catch (e) {
          errors.add('$e');
        }
      }
    }
  }
  return (previews: found, errors: errors);
}
