import 'dart:convert';
import 'dart:io';

import '../../../core/models/remote.dart';

const String kMissingLinuxTerminalMessage =
    r'No supported terminal emulator found. Set $TERMINAL or install gnome-terminal, konsole, or xterm.';

final RegExp _kSshControlCharRe = RegExp(r'[\x00-\x1f\x7f]');
final RegExp _kSshKeyUnsafeShellChars = RegExp(r'''[&|<>^%"'`;!]''');
final RegExp _kSshHostLineRe = RegExp(
  r'^host(?:[ \t]+|=)(.+)$',
  caseSensitive: false,
);
final RegExp _kWhitespaceRe = RegExp(r'\s');

bool isValidSshDestination(String raw) => parseSshDestination(raw) != null;

/// Validates an SSH identity file path for interactive shell terminal launch,
/// rejecting control characters, flag-like leading `-`, and shell metacharacters.
bool isValidSshIdentityFileForShell(String raw) {
  if (_kSshControlCharRe.hasMatch(raw)) return false;
  if (_kSshKeyUnsafeShellChars.hasMatch(raw)) return false;
  final trimmed = raw.trim();
  if (trimmed.isEmpty || trimmed.startsWith('-')) return false;
  return true;
}

String _quotePosixShellArg(String value) {
  if (!_kWhitespaceRe.hasMatch(value)) return value;
  return "'${value.replaceAll("'", r"'\''")}'";
}

List<String> parseSshConfigHosts(String configContents) {
  final hosts = <String>[];
  for (final raw in LineSplitter.split(configContents)) {
    final hashIdx = raw.indexOf('#');
    final line = (hashIdx >= 0 ? raw.substring(0, hashIdx) : raw).trim();
    if (line.isEmpty) continue;
    final match = _kSshHostLineRe.firstMatch(line);
    if (match == null) continue;
    final rest = match.group(1) ?? '';
    for (final part in rest.trim().split(RegExp(r'\s+'))) {
      if (part.isEmpty ||
          part.startsWith('!') ||
          part.startsWith('-') ||
          part.contains('*') ||
          part.contains('?') ||
          part.contains('%')) {
        continue;
      }
      if (isValidSshDestination(part) && !hosts.contains(part)) {
        hosts.add(part);
      }
    }
  }
  return hosts;
}

String escapeAppleScriptString(String value) {
  return value
      .replaceAll(r'\', r'\\')
      .replaceAll('"', r'\"')
      .replaceAll('\r', r'\r')
      .replaceAll('\n', r'\n');
}

List<({String executable, List<String> arguments})> buildSshLaunchCandidates(
  String host, {
  String? identityFile,
  bool? isWindows,
  bool? isMacOS,
  Map<String, String>? environment,
}) {
  final parsed = parseSshDestination(host);
  if (parsed == null) return const [];
  final rawKey = (identityFile ?? '').trim();
  if (rawKey.isNotEmpty && !isValidSshIdentityFileForShell(rawKey)) {
    return const [];
  }
  final port = parsed.port;
  final destination = (port == null
          ? parsed.destination
          : parsed.destination.substring(
              0,
              parsed.destination.length - port.length - 1,
            ))
      .replaceAll('[', '')
      .replaceAll(']', '');
  final ssh = [
    'ssh',
    if (rawKey.isNotEmpty) ...['-i', rawKey, '-o', 'IdentitiesOnly=yes'],
    if (port != null) ...['-p', port],
    '--',
    destination,
  ];
  final win = isWindows ?? Platform.isWindows;
  final mac = isMacOS ?? Platform.isMacOS;
  if (win) {
    return [
      (
        executable: 'cmd.exe',
        arguments: ['/c', 'start', '', 'cmd.exe', '/k', ...ssh],
      ),
    ];
  }
  if (mac) {
    final cmdLine = ssh.map(_quotePosixShellArg).join(' ');
    final script =
        'tell application "Terminal" to do script "${escapeAppleScriptString(cmdLine)}"';
    return [(executable: 'osascript', arguments: ['-e', script])];
  }

  final env = environment ?? const <String, String>{};
  final candidates = <({String executable, List<String> arguments})>[];
  final seen = <String>{};
  void add(String exe) {
    if (!seen.add(exe)) return;
    final base = exe.split('/').last;
    final flag = base == 'gnome-terminal' ? '--' : '-e';
    candidates.add((executable: exe, arguments: [flag, ...ssh]));
  }

  final envTerminal = (env['TERMINAL'] ?? '').trim();
  final isAllowedTerminal =
      envTerminal.isNotEmpty &&
      envTerminal != '.' &&
      envTerminal != '..' &&
      !envTerminal.startsWith('-') &&
      !envTerminal.startsWith('//') &&
      !envTerminal.endsWith('/') &&
      !_kSshControlCharRe.hasMatch(envTerminal) &&
      !_kWhitespaceRe.hasMatch(envTerminal) &&
      (envTerminal.startsWith('/') ||
          (!envTerminal.contains('/') && !envTerminal.contains(r'\')));
  if (isAllowedTerminal) {
    add(envTerminal);
  }
  add('x-terminal-emulator');
  add('gnome-terminal');
  add('konsole');
  add('xterm');
  return candidates;
}

({String executable, List<String> arguments})? buildSshLaunchCommand(
  String host, {
  String? identityFile,
  bool? isWindows,
  bool? isMacOS,
  Map<String, String>? environment,
  bool Function(String executable)? commandExists,
}) {
  final candidates = buildSshLaunchCandidates(
    host,
    identityFile: identityFile,
    isWindows: isWindows,
    isMacOS: isMacOS,
    environment: environment,
  );
  if (candidates.isEmpty) return null;
  if (commandExists == null) return candidates.first;
  for (final candidate in candidates) {
    if (commandExists(candidate.executable)) return candidate;
  }
  return null;
}
