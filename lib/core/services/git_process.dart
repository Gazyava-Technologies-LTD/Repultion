import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

class GitResult {
  const GitResult(this.exitCode, this.stdout, this.stderr);

  final int exitCode;
  final String stdout;
  final String stderr;

  bool get ok => exitCode == 0;
}

typedef GitProcessStarter = Future<Process> Function(
  String executable,
  List<String> arguments, {
  String? workingDirectory,
  Map<String, String>? environment,
});

final _starterKey = Object();

@visibleForTesting
T withGitProcessStarter<T>(T Function() run, GitProcessStarter start) =>
    runZoned(run, zoneValues: {_starterKey: start});

/// Starts Git with the shared safeguards, including for streamed binary output.
Future<Process> startGitProcess(
  List<String> args, {
  required String workingDirectory,
  Map<String, String>? environment,
}) {
  final start =
      Zone.current[_starterKey] as GitProcessStarter? ?? Process.start;
  return start(
    'git',
    ['-c', 'core.fsmonitor=false', '-c', 'core.hooksPath=/dev/null', ...args],
    workingDirectory: workingDirectory,
    environment: {...?environment, 'GIT_TERMINAL_PROMPT': '0'},
  );
}

Future<GitResult> runGitProcess(
  List<String> args, {
  required String workingDirectory,
  Duration timeout = const Duration(minutes: 2),
  bool network = false,
  Map<String, String>? environment,
}) async {
  const timeoutResult = GitResult(-1, '', 'git timed out');
  var expired = false;
  void Function()? stopProcess;

  Future<GitResult> run(List<String> command) async {
    if (expired) return timeoutResult;
    final process = await startGitProcess(
      command,
      workingDirectory: workingDirectory,
      environment: environment,
    );
    const decoder = Utf8Decoder(allowMalformed: true);
    final stdout = StreamIterator(process.stdout.transform(decoder));
    final stderr = StreamIterator(process.stderr.transform(decoder));
    final result = (
      process.exitCode,
      _readOutput(stdout),
      _readOutput(stderr),
    ).wait;

    void stop() {
      process.kill(ProcessSignal.sigkill);
      // A child process may still hold the pipes open after Git exits.
      unawaited(stdout.cancel());
      unawaited(stderr.cancel());
    }

    stopProcess = stop;
    // Process.start cannot be cancelled. Clean up if it resolves after timeout.
    if (expired) stop();
    try {
      final (code, out, err) = await result;
      return GitResult(code, out, err);
    } finally {
      stopProcess = null;
    }
  }

  Future<GitResult> execute() async {
    if (network &&
        (environment?['GIT_SSH_COMMAND'] ??
                Platform.environment['GIT_SSH_COMMAND']) ==
            null &&
        (environment?['GIT_SSH'] ?? Platform.environment['GIT_SSH']) == null) {
      final config = await run(['config', '--get', 'core.sshCommand']);
      if (config.exitCode == 1) {
        return run(['-c', 'core.sshCommand=ssh -o BatchMode=yes', ...args]);
      }
      if (!config.ok) return config;
    }
    return run(args);
  }

  return execute().timeout(
    timeout,
    onTimeout: () {
      expired = true;
      stopProcess?.call();
      return timeoutResult;
    },
  );
}

Future<String> _readOutput(StreamIterator<String> chunks) async {
  final output = StringBuffer();
  while (await chunks.moveNext()) {
    output.write(chunks.current);
  }
  return output.toString();
}
