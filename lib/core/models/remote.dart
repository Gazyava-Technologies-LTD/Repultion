import 'dart:convert';

const String kRemotingService = 'exa.remoting.RemotingService';

final RegExp _kSshControlChars = RegExp(r'[\x00-\x1f\x7f]');
final RegExp _kSshHostDirective = RegExp(
  r'^host(?:[ \t]+|=)(.+)$',
  caseSensitive: false,
);
final RegExp _kSshDestinationPattern = RegExp(
  r'^(?:[A-Za-z0-9._-]+@)?(?:[A-Za-z0-9._-]+|\[[0-9A-Fa-f:.]+\])(?::([0-9]{1,5}))?$',
);

/// Parses and validates a bare SSH destination (`user@host`, `host:2222`,
/// `[::1]:22`, or `~/.ssh/config` alias) without an `ssh://` scheme prefix.
({String destination, String? port})? parseSshDestination(String raw) {
  if (_kSshControlChars.hasMatch(raw)) return null;
  final trimmed = raw.trim();
  if (trimmed.isEmpty || trimmed.startsWith('-') || trimmed.contains('/')) {
    return null;
  }
  final atIdx = trimmed.indexOf('@');
  final hostPart = atIdx >= 0 ? trimmed.substring(atIdx + 1) : trimmed;
  if (hostPart.isEmpty || hostPart.startsWith('-')) return null;
  final match = _kSshDestinationPattern.firstMatch(trimmed);
  if (match == null) return null;
  final portStr = match.group(1);
  if (portStr != null) {
    final port = int.tryParse(portStr);
    if (port == null || port < 1 || port > 65535) return null;
  }
  return (destination: trimmed, port: portStr);
}

/// Normalizes a user-entered SSH destination (`user@host`, `host:2222`,
/// `~/.ssh/config` alias, or `ssh://...`) into a `remoteMultiHop` URL expected
/// by `exa.remoting.RemotingService/ConnectRemote`.
String? normalizeSshMultiHop(String raw) {
  if (_kSshControlChars.hasMatch(raw)) return null;
  var trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  if (trimmed.toLowerCase().startsWith('ssh://')) {
    trimmed = trimmed.substring(6).trim();
  }
  final parsed = parseSshDestination(trimmed);
  if (parsed == null) return null;
  return 'ssh://${parsed.destination}';
}

/// Extracts the human-readable `user@host[:port]` target from a `remoteMultiHop`.
String sshHostLabelFromMultiHop(String multiHop) {
  final trimmed = multiHop.trim();
  if (trimmed.toLowerCase().startsWith('ssh://')) {
    return trimmed.substring(6);
  }
  return trimmed;
}

/// Extracts concrete host aliases from an OpenSSH `~/.ssh/config` file.
List<String> parseAutodetectedSshConfigHosts(String configContents) {
  final hosts = <String>[];
  for (final raw in LineSplitter.split(configContents)) {
    final hashIdx = raw.indexOf('#');
    final line = (hashIdx >= 0 ? raw.substring(0, hashIdx) : raw).trim();
    if (line.isEmpty) continue;
    final match = _kSshHostDirective.firstMatch(line);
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
      if (normalizeSshMultiHop(part) != null && !hosts.contains(part)) {
        hosts.add(part);
      }
    }
  }
  return hosts;
}

/// Returns `true` when [raw] is a syntactically safe path for an SSH identity
/// file (`-i`), rejecting control characters and leading `-` flags.
bool isValidSshIdentityFilePath(String raw) {
  if (_kSshControlChars.hasMatch(raw)) return false;
  final trimmed = raw.trim();
  if (trimmed.isEmpty || trimmed.startsWith('-')) return false;
  return true;
}

/// Returns the filename portion of an SSH identity file path for compact UI labels.
String sshIdentityFileLabel(String identityFile) {
  final trimmed = identityFile.trim();
  if (trimmed.isEmpty) return '';
  final normalized = trimmed.replaceAll('\\', '/');
  final idx = normalized.lastIndexOf('/');
  return idx >= 0 && idx + 1 < normalized.length
      ? normalized.substring(idx + 1)
      : normalized;
}

/// Descriptor for a saved, autodetected, or connected remote host
/// (`exa.remoting.RemoteDescriptor`).
class RemoteHostDescriptor {
  const RemoteHostDescriptor({
    required this.remoteMultiHop,
    this.name = '',
    this.description = '',
    this.type = 'ssh',
    this.identityFile = '',
  });

  final String remoteMultiHop;
  final String name;
  final String description;
  final String type;
  final String identityFile;

  String get displayName {
    final trimmed = name.trim();
    if (trimmed.isNotEmpty) return trimmed;
    return sshHostLabelFromMultiHop(remoteMultiHop);
  }

  String get hostTarget => sshHostLabelFromMultiHop(remoteMultiHop);

  String get identityFileName => sshIdentityFileLabel(identityFile);

  factory RemoteHostDescriptor.fromJson(Map<String, dynamic> json) {
    return RemoteHostDescriptor(
      remoteMultiHop:
          json['remoteMultiHop']?.toString() ??
          json['remote_multi_hop']?.toString() ??
          '',
      name: json['name']?.toString() ?? '',
      description: json['description']?.toString() ?? '',
      type: json['type']?.toString() ?? 'ssh',
      identityFile:
          json['identityFile']?.toString() ??
          json['identity_file']?.toString() ??
          '',
    );
  }

  Map<String, dynamic> toJson() => {
    'remoteMultiHop': remoteMultiHop,
    if (name.isNotEmpty) 'name': name,
    if (description.isNotEmpty) 'description': description,
    if (type.isNotEmpty) 'type': type,
    if (identityFile.isNotEmpty) 'identityFile': identityFile,
  };
}

/// Interactive authentication or host-key prompt streamed during `ConnectRemote`.
class RemoteConnectionPrompt {
  const RemoteConnectionPrompt({
    required this.remoteId,
    required this.message,
    this.isSecret = false,
  });

  final String remoteId;
  final String message;
  final bool isSecret;
}
