import 'package:path/path.dart' as p;

import 'parsing.dart';

/// Returns true if [pathOrName] refers to an internal Antigravity/plugin/sidecar
/// directory or synthetic workspace that should never appear as a user project
/// or conversation in the sidebar.
String _decodeToFixedPoint(String input, {int maxIterations = 3}) {
  var current = input;
  for (var i = 0; i < maxIterations; i++) {
    final decoded = safeDecodeUri(current);
    if (decoded == current) break;
    current = decoded;
  }
  return current;
}

bool _matchesInternalNormalized(
  String candidate, {
  bool includePluginPrefix = true,
}) {
  final norm = p.posix.normalize(candidate);
  final dirNorm = norm.endsWith('/') ? norm : '$norm/';
  final rootedDirNorm = dirNorm.startsWith('/') ? dirNorm : '/$dirNorm';
  return rootedDirNorm.contains('/.gemini/config/plugins/') ||
      rootedDirNorm.contains('/.gemini/antigravity/builtin/') ||
      rootedDirNorm.contains('/.gemini/antigravity/brain/') ||
      rootedDirNorm.contains('/.gemini/antigravity/scratch/') ||
      norm.contains('android-cli-plugin/device-hub') ||
      norm.contains('android-cli-plugin/compose-preview') ||
      norm.contains('swarm/swarm_board') ||
      norm == 'swarm_board' ||
      (includePluginPrefix && norm.contains('antigravity-plugins-'));
}

bool isInternalAntigravityPath(String pathOrName) {
  final raw = _decodeToFixedPoint(pathOrName.trim())
      .replaceAll('\\', '/')
      .toLowerCase()
      .trim();
  if (raw.isEmpty) return false;
  if (raw.startsWith('file://')) {
    final rest = raw.substring('file://'.length);
    if (rest.startsWith('/')) {
      return _matchesInternalNormalized(rest);
    }
    if (rest.startsWith('localhost/')) {
      return _matchesInternalNormalized(rest.substring('localhost'.length));
    }
    final slash = rest.indexOf('/');
    final afterAuthority = slash >= 0 ? rest.substring(slash) : '';
    if (afterAuthority.isNotEmpty &&
        _matchesInternalNormalized(afterAuthority)) {
      return true;
    }
    // Malformed two-slash file:// URIs may place internal roots (.gemini,
    // swarm, android-cli-plugin) in the authority slot, but arbitrary hostnames
    // must not trigger the broad antigravity-plugins- substring match.
    return _matchesInternalNormalized(rest, includePluginPrefix: false);
  }
  return _matchesInternalNormalized(raw);
}

class ProjectItem {
  const ProjectItem({
    required this.id,
    required this.name,
    this.conversationIds = const [],
    this.workspaceUris = const [],
    this.archived = false,
    this.isCloud = false,
    this.updatedAt,
  });

  final String id;
  final String name;
  final List<String> conversationIds;
  final List<String> workspaceUris;
  final bool archived;
  final bool isCloud;
  final DateTime? updatedAt;

  /// True for synthetic or internal plugin/sidecar projects (e.g. `outside-of-project`,
  /// `android-cli-plugin/device-hub`, `swarm/swarm_board`) hidden from the sidebar.
  bool get isInternalProject {
    if (archived) return true;
    if (id == 'outside-of-project' || name.toLowerCase() == 'outside of project') {
      return true;
    }
    if (isInternalAntigravityPath(id) || isInternalAntigravityPath(name)) {
      return true;
    }
    return workspaceUris.any(isInternalAntigravityPath);
  }

  factory ProjectItem.fromJson(Map<String, dynamic> json) {
    final convs = <String>[];
    final pc = json['projectConversations'] as Map<String, dynamic>?;
    final rawConvs = pc?['conversations'] as List<dynamic>? ?? const [];
    for (final c in rawConvs) {
      if (c is Map<String, dynamic>) {
        final cid = c['conversationId']?.toString() ?? '';
        if (cid.isNotEmpty) convs.add(cid);
      }
    }

    final ws = <String>[];
    final resources = json['projectResources'] as Map<String, dynamic>?;
    if (resources != null) {
      _collectUris(resources, ws);
    }

    final rawName = json['name']?.toString().trim() ?? '';
    final id = json['id']?.toString() ?? '';
    final displayName = rawName.isNotEmpty
        ? rawName
        : (ws.isNotEmpty
            ? shortFileName(ws.first)
            : (id == 'outside-of-project' ? 'General' : id));

    final bt = json['backendType'];
    final btStr = bt?.toString() ?? '';
    final isCloud = bt == 2 ||
        bt == 3 ||
        btStr == 'BACKEND_TYPE_REMOTE_AICODE' ||
        btStr == 'BACKEND_TYPE_REMOTE_ENTERPRISE';

    return ProjectItem(
      id: id,
      name: displayName,
      conversationIds: convs,
      workspaceUris: ws,
      archived: json['archived'] == true,
      isCloud: isCloud,
      updatedAt: parseTimestamp(json['updatedAt']),
    );
  }
}

final RegExp _kUriSchemePrefix = RegExp(r'^[A-Za-z][A-Za-z0-9+.-]+://');
final RegExp _kWindowsDrivePrefix = RegExp(r'^[A-Za-z]:(?:[/\\]|$)');
final RegExp _kWindowsDriveRelative = RegExp(r'^[A-Za-z]:(?![/\\])');

bool _hasUriScheme(String value) {
  if (_kWindowsDrivePrefix.hasMatch(value)) return false;
  final scheme = Uri.tryParse(value)?.scheme ?? '';
  if (scheme.length > 1) return true;
  return _kUriSchemePrefix.hasMatch(value);
}

void _collectUris(Object node, List<String> out) {
  if (node is Map) {
    for (final entry in node.entries) {
      final k = entry.key.toString().toLowerCase();
      final v = entry.value;
      if (v is String && (k.contains('uri') || k.contains('path'))) {
        final trimmed = v.trim();
        if (trimmed.isEmpty || trimmed.contains('\u0000')) continue;
        if (_kWindowsDriveRelative.hasMatch(trimmed)) continue;
        final uri =
            trimmed.toLowerCase().startsWith('file://') ||
                _hasUriScheme(trimmed)
            ? trimmed
            : pathToFileUri(trimmed);
        if (!out.contains(uri)) out.add(uri);
      } else if (v != null) {
        _collectUris(v, out);
      }
    }
  } else if (node is List) {
    for (final item in node) {
      if (item != null) _collectUris(item, out);
    }
  }
}
