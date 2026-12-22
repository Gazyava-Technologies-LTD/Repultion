import 'dart:convert';
import 'dart:io';


final RegExp _kSshControlCharRe = RegExp(r'[\x00-\x1f\x7f]');
final RegExp _kSshHostLineRe = RegExp(
  r'^host(?:[ \t]+|=)(.+)$',
  caseSensitive: false,
);
final RegExp _kSshDestinationRe = RegExp(
  r'^(?:[A-Za-z0-9._-]+@)?(?:[A-Za-z0-9.-]+|\[[0-9A-Fa-f:.]+\])(?::([0-9]{1,5}))?$',
);

bool isValidSshDestination(String raw) {
  if (_kSshControlCharRe.hasMatch(raw)) return false;
  final trimmed = raw.trim();
  if (trimmed.isEmpty || trimmed.startsWith('-')) return false;
  final atIdx = trimmed.indexOf('@');
  final hostPart = atIdx >= 0 ? trimmed.substring(atIdx + 1) : trimmed;
  if (hostPart.isEmpty || hostPart.startsWith('-')) return false;
  final match = _kSshDestinationRe.firstMatch(trimmed);
  if (match == null) return false;
  final portStr = match.group(1);
  if (portStr != null) {
    final port = int.tryParse(portStr);
    if (port == null || port < 1 || port > 65535) return false;
  }
  return true;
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

({String executable, List<String> arguments})? buildSshLaunchCommand(
  String host, {
  bool? isWindows,
  bool? isMacOS,
}) {
  if (_kSshControlCharRe.hasMatch(host)) return null;
  final trimmed = host.trim();
  if (!isValidSshDestination(trimmed)) return null;
  final port = _kSshDestinationRe.firstMatch(trimmed)!.group(1);
  final destination = (port == null
      ? trimmed
      : trimmed.substring(0, trimmed.length - port.length - 1))
      .replaceAll('[', '').replaceAll(']', '');
  final ssh = ['ssh', if (port != null) ...['-p', port], '--', destination];
  final win = isWindows ?? Platform.isWindows;
  final mac = isMacOS ?? Platform.isMacOS;
  if (win) {
    return (
      executable: 'cmd.exe',
      arguments: ['/c', 'start', '', 'cmd.exe', '/k', ...ssh],
    );
  }
  if (mac) {
    final script =
        'tell application "Terminal" to do script "${escapeAppleScriptString(ssh.join(' '))}"';
    return (executable: 'osascript', arguments: ['-e', script]);
  }
  return (
    executable: 'x-terminal-emulator',
    arguments: ['-e', ...ssh],
  );
}
