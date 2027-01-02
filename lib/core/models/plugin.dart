import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../diag_reporter.dart';

import 'parsing.dart';
import 'usage.dart';

class McpPromptItem {
  const McpPromptItem({
    required this.name,
    this.description = '',
  });

  final String name;
  final String description;
}

class McpResourceItem {
  const McpResourceItem({
    required this.uri,
    this.serverName = '',
    this.name = '',
    this.description = '',
    this.mimeType = '',
  });

  final String uri;
  final String serverName;
  final String name;
  final String description;
  final String mimeType;

  String get displayLabel => name.trim().isNotEmpty ? name.trim() : uri;

  factory McpResourceItem.fromJson(Map<String, dynamic> json) =>
      McpResourceItem(
        uri: (json['uri'] ?? '').toString(),
        serverName:
            (json['serverName'] ?? json['server_name'] ?? '').toString(),
        name: (json['name'] ?? '').toString(),
        description: (json['description'] ?? '').toString(),
        mimeType: (json['mimeType'] ?? json['mime_type'] ?? '').toString(),
      );
}

class McpPromptResult {
  const McpPromptResult({
    this.description = '',
    this.messages = const [],
  });

  final String description;
  final List<Map<String, dynamic>> messages;

  String get previewText {
    final parts = <String>[];
    if (description.trim().isNotEmpty) parts.add(description.trim());
    for (final msg in messages) {
      final content = msg['content'];
      if (content is Map) {
        final text = content['text']?.toString().trim() ?? '';
        if (text.isNotEmpty) parts.add(text);
      } else if (content is String && content.trim().isNotEmpty) {
        parts.add(content.trim());
      }
    }
    return parts.join('\n\n');
  }

  factory McpPromptResult.fromJson(Map<String, dynamic> json) {
    final rawMsgs = json['messages'] as List<dynamic>? ?? const [];
    return McpPromptResult(
      description: (json['description'] ?? '').toString(),
      messages: List<Map<String, dynamic>>.unmodifiable(
        rawMsgs.whereType<Map<String, dynamic>>(),
      ),
    );
  }
}

class CustomMarketplaceItem {
  const CustomMarketplaceItem({
    required this.name,
    this.source = '',
    this.gitRef = '',
    this.sparsePaths = const [],
    this.autoSync = false,
    this.pluginCount = 0,
    this.error = '',
  });

  final String name;
  final String source;
  final String gitRef;
  final List<String> sparsePaths;
  final bool autoSync;
  final int pluginCount;
  final String error;

  factory CustomMarketplaceItem.fromJson(Map<String, dynamic> json) {
    final rawPaths =
        (json['sparsePaths'] ?? json['sparse_paths']) as List<dynamic>? ??
        const [];
    return CustomMarketplaceItem(
      name: (json['name'] ?? json['id'] ?? '').toString(),
      source: (json['source'] ?? json['url'] ?? '').toString(),
      gitRef: (json['gitRef'] ?? json['git_ref'] ?? '').toString(),
      sparsePaths: List<String>.unmodifiable(
        rawPaths.map((e) => e.toString()).where((s) => s.isNotEmpty),
      ),
      autoSync: json['autoSync'] == true || json['auto_sync'] == true,
      pluginCount:
          (json['pluginCount'] ?? json['plugin_count'] as num?)?.toInt() ?? 0,
      error: (json['error'] ?? '').toString(),
    );
  }
}

class CustomizationStateItem {
  const CustomizationStateItem({
    required this.path,
    this.name = '',
    this.kind = '',
    this.scope = '',
    this.enabled = true,
    this.description = '',
  });

  final String path;
  final String name;
  final String kind;
  final String scope;
  final bool enabled;
  final String description;

  factory CustomizationStateItem.fromJson(Map<String, dynamic> json) =>
      CustomizationStateItem(
        path: (json['path'] ?? json['filePath'] ?? '').toString(),
        name: (json['name'] ?? '').toString(),
        kind: (json['kind'] ?? json['type'] ?? '').toString(),
        scope: (json['scope'] ?? '').toString(),
        enabled: json['disabled'] != true && json['enabled'] != false,
        description: (json['description'] ?? '').toString(),
      );
}

class ExternalAgentMigrationItem {
  const ExternalAgentMigrationItem({
    required this.id,
    this.title = '',
    this.source = '',
    this.kind = '',
    this.path = '',
  });

  final String id;
  final String title;
  final String source;
  final String kind;
  final String path;

  String get displayLabel => title.trim().isNotEmpty ? title.trim() : id;

  factory ExternalAgentMigrationItem.fromJson(Map<String, dynamic> json) =>
      ExternalAgentMigrationItem(
        id: (json['id'] ?? json['itemId'] ?? '').toString(),
        title: (json['title'] ?? json['name'] ?? '').toString(),
        source: (json['source'] ?? json['agent'] ?? '').toString(),
        kind: (json['kind'] ?? json['type'] ?? '').toString(),
        path: (json['path'] ?? json['filePath'] ?? '').toString(),
      );
}

class ExternalAgentMigrationSession {
  const ExternalAgentMigrationSession({
    required this.id,
    this.title = '',
    this.source = '',
  });

  final String id;
  final String title;
  final String source;

  String get displayLabel => title.trim().isNotEmpty ? title.trim() : id;

  factory ExternalAgentMigrationSession.fromJson(Map<String, dynamic> json) =>
      ExternalAgentMigrationSession(
        id: (json['id'] ?? json['sessionId'] ?? '').toString(),
        title: (json['title'] ?? json['name'] ?? '').toString(),
        source: (json['source'] ?? json['agent'] ?? '').toString(),
      );
}

class ExternalAgentMigrationsResult {
  const ExternalAgentMigrationsResult({
    this.items = const [],
    this.sessions = const [],
  });

  final List<ExternalAgentMigrationItem> items;
  final List<ExternalAgentMigrationSession> sessions;

  bool get isEmpty => items.isEmpty && sessions.isEmpty;

  factory ExternalAgentMigrationsResult.fromJson(Map<String, dynamic> json) {
    final rawItems =
        (json['items'] ?? json['migrationItems'] ?? const <dynamic>[])
            as List<dynamic>;
    final rawSessions =
        (json['sessions'] ?? json['migrationSessions'] ?? const <dynamic>[])
            as List<dynamic>;
    return ExternalAgentMigrationsResult(
      items: List<ExternalAgentMigrationItem>.unmodifiable(
        rawItems
            .whereType<Map<String, dynamic>>()
            .map(ExternalAgentMigrationItem.fromJson)
            .where((e) => e.id.isNotEmpty),
      ),
      sessions: List<ExternalAgentMigrationSession>.unmodifiable(
        rawSessions
            .whereType<Map<String, dynamic>>()
            .map(ExternalAgentMigrationSession.fromJson)
            .where((e) => e.id.isNotEmpty),
      ),
    );
  }
}

class ContextProviderInfo {
  const ContextProviderInfo({
    required this.id,
    this.label = '',
    this.description = '',
    this.pluginName = '',
    this.iconUri = '',
  });

  final String id;
  final String label;
  final String description;
  final String pluginName;
  final String iconUri;

  String get displayLabel => label.trim().isNotEmpty ? label.trim() : id;

  factory ContextProviderInfo.fromJson(Map<String, dynamic> json) =>
      ContextProviderInfo(
        id: (json['id'] ?? json['providerId'] ?? json['provider_id'] ?? '')
            .toString(),
        label: (json['label'] ?? json['name'] ?? json['displayName'] ?? '')
            .toString(),
        description: (json['description'] ?? '').toString(),
        pluginName:
            (json['pluginName'] ?? json['plugin_name'] ?? '').toString(),
        iconUri: (json['iconUri'] ?? json['icon_uri'] ?? '').toString(),
      );
}

class ContextProviderItem {
  const ContextProviderItem({
    required this.uri,
    this.label = '',
    this.description = '',
    this.iconUri = '',
  });

  final String uri;
  final String label;
  final String description;
  final String iconUri;

  String get displayLabel => label.trim().isNotEmpty ? label.trim() : uri;

  factory ContextProviderItem.fromJson(Map<String, dynamic> json) =>
      ContextProviderItem(
        uri: (json['uri'] ?? '').toString(),
        label: (json['label'] ?? json['name'] ?? '').toString(),
        description: (json['description'] ?? '').toString(),
        iconUri: (json['iconUri'] ?? json['icon_uri'] ?? '').toString(),
      );
}

class ContextSearchResult {
  const ContextSearchResult({
    this.items = const [],
    this.nextPageToken = '',
    this.cacheTtlSeconds = 0,
    this.reason = '',
    this.failureKind = '',
    this.userHelp = '',
  });

  final List<ContextProviderItem> items;
  final String nextPageToken;
  final int cacheTtlSeconds;
  final String reason;
  final String failureKind;
  final String userHelp;

  factory ContextSearchResult.fromJson(Map<String, dynamic> json) {
    final rawItems = json['items'] as List<dynamic>? ?? const [];
    return ContextSearchResult(
      items: List<ContextProviderItem>.unmodifiable(
        rawItems
            .whereType<Map<String, dynamic>>()
            .map(ContextProviderItem.fromJson)
            .where((e) => e.uri.isNotEmpty),
      ),
      nextPageToken:
          (json['nextPageToken'] ?? json['next_page_token'] ?? '').toString(),
      cacheTtlSeconds:
          (json['cacheTtlSeconds'] ?? json['cache_ttl_seconds'] as num?)
              ?.toInt() ??
          0,
      reason: (json['reason'] ?? '').toString(),
      failureKind:
          (json['failureKind'] ?? json['failure_kind'] ?? '').toString(),
      userHelp: (json['userHelp'] ?? json['user_help'] ?? '').toString(),
    );
  }
}

class McpServerItem {
  const McpServerItem({
    required this.name,
    required this.status,
    this.version = '',
    this.serverInfoName = '',
    this.error = '',
    this.tools = const [],
    this.prompts = const [],
    this.authUrl = '',
    this.hasAuthToken = false,
    this.needsPluginSignIn = false,
    this.disabled = false,
    this.pluginName = '',
  });

  final String name;
  final String status;
  final String version;
  final String serverInfoName;
  final String error;
  final List<String> tools;
  final List<McpPromptItem> prompts;
  final String authUrl;
  final bool hasAuthToken;
  final bool needsPluginSignIn;
  final bool disabled;
  final String pluginName;

  /// Formats a raw version string as a compact badge (e.g. `7.2.0` -> `v7.2.0`).
  static String formatVersionBadge(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '';
    if (trimmed.startsWith('v') || trimmed.startsWith('V')) {
      return 'v${trimmed.substring(1)}';
    }
    return RegExp(r'^\d').hasMatch(trimmed) ? 'v$trimmed' : trimmed;
  }

  String get displayVersion => formatVersionBadge(version);

  String get normalizedStatus {
    final upper = status.trim().toUpperCase();
    const prefix = 'MCP_SERVER_STATUS_';
    return upper.startsWith(prefix) ? upper.substring(prefix.length) : upper;
  }

  bool get isReady =>
      !disabled &&
      const {'READY', 'CONNECTED', 'AUTHENTICATED', 'AUTHORIZED'}.contains(
        normalizedStatus,
      );

  String get statusLabel {
    if (disabled) return 'Disabled';
    return switch (normalizedStatus) {
      'READY' || 'CONNECTED' || 'AUTHENTICATED' || 'AUTHORIZED' => 'Ready',
      'PENDING' || 'CONNECTING' || 'STARTING' => 'Connecting…',
      'ERROR' || 'FAILED' => 'Error',
      'DISABLED_BY_ADMIN' => 'Disabled by admin',
      'DISABLED' => 'Disabled',
      'NEEDS_AUTH' ||
      'NEEDS_SIGN_IN' ||
      'UNAUTHENTICATED' ||
      'AUTH_REQUIRED' => 'Sign in required',
      '' || 'UNSPECIFIED' || 'UNKNOWN' => 'Unknown',
      final other =>
        other
            .toLowerCase()
            .split('_')
            .where((w) => w.isNotEmpty)
            .map((w) => '${w[0].toUpperCase()}${w.substring(1)}')
            .join(' '),
    };
  }

  bool get needsAuth {
    if (disabled) return false;
    final normalizedStatus = status.trim().toUpperCase();
    const needsAuthStatuses = {
      'NEEDS_AUTH',
      'MCP_SERVER_STATUS_NEEDS_AUTH',
      'NEEDS_SIGN_IN',
      'MCP_SERVER_STATUS_NEEDS_SIGN_IN',
      'UNAUTHENTICATED',
      'MCP_SERVER_STATUS_UNAUTHENTICATED',
      'AUTH_REQUIRED',
      'MCP_SERVER_STATUS_AUTH_REQUIRED',
    };
    return needsPluginSignIn ||
        needsAuthStatuses.contains(normalizedStatus) ||
        (!hasAuthToken && authUrl.isNotEmpty);
  }

  static String _inferVersionFromSpec(Map<String, dynamic> spec) {
    final rawArgs = spec['args'];
    final candidates = <String>[
      if (rawArgs is List)
        for (final arg in rawArgs) arg?.toString() ?? '',
      spec['command']?.toString() ?? '',
    ];
    for (final raw in candidates) {
      final candidate = raw.trim();
      if (candidate.isEmpty) continue;
      // Only inspect local script/package entrypoints (e.g. node_modules/<pkg>/scripts/cli.mjs).
      final lower = candidate.toLowerCase();
      if (!lower.endsWith('.js') &&
          !lower.endsWith('.mjs') &&
          !lower.endsWith('.cjs')) {
        continue;
      }
      try {
        var dir = Directory(p.dirname(candidate));
        for (var depth = 0; depth < 3; depth++) {
          final pkgFile = File(p.join(dir.path, 'package.json'));
          if (pkgFile.existsSync()) {
            final parsed = jsonDecode(pkgFile.readAsStringSync());
            if (parsed is Map) {
              final v = parsed['version']?.toString().trim() ?? '';
              if (v.isNotEmpty) return v;
            }
            break;
          }
          final parent = dir.parent;
          if (parent.path == dir.path) break;
          dir = parent;
        }
      } catch (_) {
        // ignore-silent-catch: Best-effort local package.json version lookup may hit missing or unreadable paths.
      }
    }
    return '';
  }

  factory McpServerItem.fromJson(Map<String, dynamic> json) {
    final spec = json['spec'] as Map<String, dynamic>? ?? const {};
    final info =
        (json['serverInfo'] ?? json['server_info']) as Map<String, dynamic>? ??
        const {};
    final rawTools = json['tools'] as List<dynamic>? ?? const [];
    final toolNames = rawTools
        .whereType<Map<String, dynamic>>()
        .map((t) => t['name']?.toString() ?? '')
        .where((s) => s.isNotEmpty)
        .toList();
    final rawPrompts = json['prompts'] as List<dynamic>? ?? const [];
    final promptItems = rawPrompts
        .whereType<Map<String, dynamic>>()
        .map((p) => McpPromptItem(
              name: p['name']?.toString() ?? '',
              description: p['description']?.toString() ?? '',
            ))
        .where((p) => p.name.isNotEmpty)
        .toList();
    final directVersion =
        (info['version'] ?? json['version'] ?? spec['version'] ?? '')
            .toString()
            .trim();
    final resolvedVersion = directVersion.isNotEmpty
        ? directVersion
        : _inferVersionFromSpec(spec);
    return McpServerItem(
      name: spec['serverName']?.toString() ??
          info['name']?.toString() ??
          spec['name']?.toString() ??
          'MCP Server',
      status: json['status']?.toString() ?? 'UNKNOWN',
      version: resolvedVersion,
      serverInfoName: info['name']?.toString().trim() ?? '',
      error: json['error']?.toString() ?? '',
      tools: toolNames,
      prompts: promptItems,
      authUrl: json['authUrl']?.toString() ?? '',
      hasAuthToken: json['hasAuthToken'] == true,
      needsPluginSignIn: json['needsPluginSignIn'] == true,
      disabled: spec['disabled'] == true,
      pluginName: (json['pluginName'] ??
              spec['pluginName'] ??
              json['pluginId'] ??
              spec['pluginId'] ??
              '')
          .toString()
          .trim(),
    );
  }
}

({String label, String filePath, String absolutePath, String description})
_parseCustomizationScope(Object? raw) {
  if (raw == null) {
    return (label: '', filePath: '', absolutePath: '', description: '');
  }
  if (raw is String) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty || trimmed.startsWith('{')) {
      return (label: '', filePath: '', absolutePath: '', description: '');
    }
    return (label: trimmed, filePath: '', absolutePath: '', description: '');
  }
  if (raw is! Map) {
    return (label: '', filePath: '', absolutePath: '', description: '');
  }
  final map = Map<String, dynamic>.from(raw);
  final effective = map['scope'] is Map
      ? Map<String, dynamic>.from(map['scope'] as Map)
      : map;

  var label = '';
  Map<String, dynamic>? payload;
  for (final entry in const <(String, String)>[
    ('globalScope', 'Global'),
    ('global_scope', 'Global'),
    ('projectScope', 'Project'),
    ('project_scope', 'Project'),
    ('localScope', 'Local'),
    ('local_scope', 'Local'),
    ('workspaceScope', 'Workspace'),
    ('workspace_scope', 'Workspace'),
    ('userScope', 'User'),
    ('user_scope', 'User'),
    ('pluginScope', 'Plugin'),
    ('plugin_scope', 'Plugin'),
    ('builtinScope', 'Built-in'),
    ('builtin_scope', 'Built-in'),
  ]) {
    if (effective.containsKey(entry.$1)) {
      label = entry.$2;
      final value = effective[entry.$1];
      if (value is Map) {
        payload = Map<String, dynamic>.from(value);
      }
      break;
    }
  }

  String readStr(Map<String, dynamic>? source, List<String> keys) {
    if (source == null) return '';
    for (final key in keys) {
      final value = source[key];
      if (value is String && value.trim().isNotEmpty) return value.trim();
    }
    return '';
  }

  return (
    label: label,
    filePath: readStr(payload, const ['filePath', 'file_path']),
    absolutePath: readStr(payload, const [
      'absoluteFilePath',
      'absolute_file_path',
      'absolutePath',
      'absolute_path',
      'path',
    ]),
    description: readStr(payload, const ['description']),
  );
}

String _nonEmptyStr(Object? value) =>
    value is String ? value.trim() : '';

String _deriveRuleDisplayName({
  required String title,
  required String path,
  required String filePath,
  required String memoryId,
}) {
  if (title.isNotEmpty) return title;
  final normalized = path.replaceAll('\\', '/');
  if (normalized.isNotEmpty) {
    final segments = normalized.split('/').where((s) => s.isNotEmpty).toList();
    final pluginsIdx = segments.lastIndexOf('plugins');
    if (pluginsIdx >= 0 && pluginsIdx + 2 < segments.length) {
      final pluginName = segments[pluginsIdx + 1];
      final fileName = segments.last;
      if (pluginName.isNotEmpty && fileName.isNotEmpty) {
        return '$pluginName / $fileName';
      }
    }
    if (filePath.isNotEmpty) return filePath;
    if (segments.isNotEmpty) return segments.last;
  }
  if (filePath.isNotEmpty) return filePath;
  if (memoryId.isNotEmpty) return memoryId;
  return 'Rule';
}

String _firstRuleContentSnippet(String content) {
  final trimmed = content.trim();
  if (trimmed.isEmpty) return '';
  final lines = trimmed.split('\n');
  var idx = 0;
  if (lines.isNotEmpty && lines.first.trim() == '---') {
    idx = 1;
    while (idx < lines.length && lines[idx].trim() != '---') {
      idx++;
    }
    if (idx < lines.length) idx++;
  }
  for (; idx < lines.length; idx++) {
    final line = lines[idx].trim().replaceFirst(RegExp(r'^#+\s*'), '').trim();
    if (line.isEmpty) continue;
    return line.length > 120 ? '${line.substring(0, 120)}…' : line;
  }
  return '';
}

class CustomizationItem {
  const CustomizationItem({
    required this.kind,
    required this.name,
    this.description = '',
    this.path = '',
    this.scope = '',
    this.content = '',
    this.isBuiltin = false,
  });

  final String kind; // skill | rule | workflow
  final String name;
  final String description;
  final String path;
  final String scope;
  final String content;
  final bool isBuiltin;

  factory CustomizationItem.fromWorkflowSpec(String kind, Map<String, dynamic> json) {
    final scopeInfo = _parseCustomizationScope(json['scope']);
    final rawPath = _nonEmptyStr(json['path']).isNotEmpty
        ? _nonEmptyStr(json['path'])
        : scopeInfo.absolutePath;
    final path = rawPath.startsWith('file://') ? fileUriToPath(rawPath) : rawPath;
    final displayName = _nonEmptyStr(json['displayName']);
    final rawName = _nonEmptyStr(json['name']);
    final fallbackName = path.isNotEmpty ? p.basename(path) : 'Unnamed';
    final rawDescription = _nonEmptyStr(json['description']);
    return CustomizationItem(
      kind: kind,
      name: displayName.isNotEmpty
          ? displayName
          : (rawName.isNotEmpty ? rawName : fallbackName),
      description: rawDescription.isNotEmpty ? rawDescription : scopeInfo.description,
      path: path,
      scope: scopeInfo.label,
      content: _nonEmptyStr(json['content']),
      isBuiltin: json['isBuiltin'] == true,
    );
  }

  factory CustomizationItem.fromRule(Map<String, dynamic> json) {
    final scopeInfo = _parseCustomizationScope(json['scope']);
    final rawPath = _nonEmptyStr(json['absolutePath']).isNotEmpty
        ? _nonEmptyStr(json['absolutePath'])
        : _nonEmptyStr(json['absolute_path']).isNotEmpty
        ? _nonEmptyStr(json['absolute_path'])
        : scopeInfo.absolutePath.isNotEmpty
        ? scopeInfo.absolutePath
        : scopeInfo.filePath;
    final path = rawPath.startsWith('file://') ? fileUriToPath(rawPath) : rawPath;
    final textMem = json['textMemory'] ?? json['text_memory'];
    final content = textMem is Map ? _nonEmptyStr(textMem['content']) : '';
    final explicitDesc = scopeInfo.description.isNotEmpty
        ? scopeInfo.description
        : _nonEmptyStr(json['description']);
    return CustomizationItem(
      kind: 'rule',
      name: _deriveRuleDisplayName(
        title: _nonEmptyStr(json['title']),
        path: path,
        filePath: scopeInfo.filePath,
        memoryId: _nonEmptyStr(json['memoryId']).isNotEmpty
            ? _nonEmptyStr(json['memoryId'])
            : _nonEmptyStr(json['memory_id']),
      ),
      description: explicitDesc.isNotEmpty
          ? explicitDesc
          : _firstRuleContentSnippet(content),
      path: path,
      scope: scopeInfo.label,
      content: content,
    );
  }
}

String formatCommaInt(int n) {
  final neg = n < 0;
  final s = n.abs().toString();
  final buf = StringBuffer();
  for (var i = 0; i < s.length; i++) {
    if (i > 0 && (s.length - i) % 3 == 0) buf.write(',');
    buf.write(s[i]);
  }
  return neg ? '-$buf' : buf.toString();
}

int _parseTokenInt(dynamic v) {
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v) ?? 0;
  return 0;
}

class TokenGroupItem {
  const TokenGroupItem({
    required this.name,
    required this.source,
    required this.numTokens,
    this.scope = '',
    this.children = const [],
  });

  final String name;
  final String source;
  final int numTokens;
  final String scope;
  final List<TokenGroupItem> children;

  String get normalizedKind {
    final key = '${source}_$name'.toUpperCase();
    if (key.contains('RULE') || key.contains('MEMOR')) return 'rules';
    if (key.contains('SKILL')) return 'skills';
    if (key.contains('MCP')) return 'mcp';
    if (key.contains('WORKFLOW')) return 'workflows';
    return 'other';
  }

  factory TokenGroupItem.fromJson(Map<String, dynamic> json) {
    final rawChildren = json['children'] as List<dynamic>? ?? const [];
    final source = (json['source'] ?? json['type'] ?? '').toString();
    final name = (json['name'] as String?)?.isNotEmpty == true
        ? json['name'] as String
        : source;
    return TokenGroupItem(
      name: name,
      source: source,
      numTokens: _parseTokenInt(json['numTokens'] ?? json['num_tokens']),
      scope: (json['customizationScope'] ?? json['customization_scope'] ?? '')
          .toString(),
      children: rawChildren
          .whereType<Map<String, dynamic>>()
          .map(TokenGroupItem.fromJson)
          .toList(),
    );
  }
}

class CustomizationTokenBase {
  const CustomizationTokenBase({
    this.groups = const [],
    this.totalTokens = 0,
    this.rulesBudget = 20000,
    this.customizationBudget = 20000,
    this.remainingRulesBudget = 20000,
    this.remainingBudget = 20000,
  });

  final List<TokenGroupItem> groups;
  final int totalTokens;
  final int rulesBudget;
  final int customizationBudget;
  final int remainingRulesBudget;
  final int remainingBudget;

  bool get hasData => groups.isNotEmpty || totalTokens > 0;

  List<TokenGroupItem> groupsForKind(String kind) =>
      groups.where((g) => g.normalizedKind == kind).toList();

  int tokensForKind(String kind) =>
      groupsForKind(kind).fold<int>(0, (sum, g) => sum + g.numTokens);

  List<TokenGroupItem> childrenForKind(String kind) =>
      groupsForKind(kind).expand((g) => g.children.isNotEmpty ? g.children : [g]).toList();

  int get rulesTokens => tokensForKind('rules');
  int get skillsTokens => tokensForKind('skills');
  int get mcpTokens => tokensForKind('mcp');
  int get otherCustomizationsTokens => groups
      .where((g) => g.normalizedKind != 'rules')
      .fold<int>(0, (sum, g) => sum + g.numTokens);

  factory CustomizationTokenBase.fromJson(Map<String, dynamic> json) {
    final breakdown = (json['customizationTokenBase'] ??
            json['customization_token_base'] ??
            json['truncatedCustomizationTokenBase'] ??
            json['truncated_customization_token_base'])
        as Map<String, dynamic>?;
    final rawGroups = breakdown?['groups'] as List<dynamic>? ?? const [];
    final rulesBudget = _parseTokenInt(json['rulesBudget'] ?? json['rules_budget']);
    final customizationBudget = _parseTokenInt(
      json['customizationBudget'] ?? json['customization_budget'],
    );
    return CustomizationTokenBase(
      groups: rawGroups
          .whereType<Map<String, dynamic>>()
          .map(TokenGroupItem.fromJson)
          .toList(),
      totalTokens: _parseTokenInt(
        breakdown?['totalTokens'] ?? breakdown?['total_tokens'],
      ),
      rulesBudget: rulesBudget > 0 ? rulesBudget : 20000,
      customizationBudget: customizationBudget > 0 ? customizationBudget : 20000,
      remainingRulesBudget: _parseTokenInt(
        json['remainingRulesBudget'] ?? json['remaining_rules_budget'],
      ),
      remainingBudget: _parseTokenInt(
        json['remainingBudget'] ?? json['remaining_budget'],
      ),
    );
  }
}

String formatInstallCount(int count) {
  if (count <= 0) return '';
  if (count < 1000) return '$count';
  final millions = count >= 1000000;
  final scaled = count / (millions ? 1000000 : 1000);
  final amount = scaled.toStringAsFixed(1).replaceFirst(RegExp(r'\.0$'), '');
  return '$amount${millions ? 'M' : 'k'}';
}

int? parseHexColorArgb(String raw) {
  var hex = raw.trim();
  if (hex.startsWith('#')) hex = hex.substring(1);
  if (!RegExp(r'^[0-9a-fA-F]+$').hasMatch(hex)) return null;
  if (hex.length == 3) {
    hex = hex.split('').map((digit) => '$digit$digit').join();
  }
  if (hex.length == 6) {
    hex = 'FF$hex';
  } else if (hex.length == 8) {
    hex = '${hex.substring(6, 8)}${hex.substring(0, 6)}';
  }
  return hex.length == 8 ? int.tryParse(hex, radix: 16) : null;
}

Map<String, dynamic>? _jsonObject(Object? value) {
  if (value is Map<String, dynamic>) return value;
  if (value is! Map) return null;
  return {
    for (final entry in value.entries)
      if (entry.key is String) entry.key as String: entry.value,
  };
}

List<Object?> _jsonList(Object? value) => value is List ? value : const [];

String _jsonText(Object? value) => value is String ? value : '';

String jsonString(Object? value) {
  if (value is String) return value;
  if (value is! Map) return '';
  try {
    return jsonEncode(value);
  } on JsonUnsupportedObjectError catch (error) {
    reportCaughtError('PLUGIN_JSON', error, null, 'DEBUG');
    return '';
  }
}

double? finiteDouble(Object? value) {
  final number = switch (value) {
    num n => n.toDouble(),
    String s => double.tryParse(s),
    _ => null,
  };
  return number != null && number.isFinite ? number : null;
}

String _repositoryUrl(Object? value) =>
    value is String ? value : _jsonObject(value)?.string('url') ?? '';

final _protoUppercase = RegExp(r'[A-Z]');

extension PluginJson on Map<String, dynamic> {
  Object? value(String key) =>
      this[key] ??
      this[key.replaceAllMapped(
        _protoUppercase,
        (m) => '_${m[0]!.toLowerCase()}',
      )];

  String string(String key, [String fallback = '']) {
    final text = _jsonText(value(key));
    return text.isNotEmpty ? text : fallback;
  }

  bool? boolean(String key) {
    final raw = value(key);
    return raw is bool ? raw : null;
  }

  bool flag(String key) => boolean(key) ?? false;

  Map<String, dynamic>? object(String key) => _jsonObject(value(key));

  List<String> strings(String key) =>
      _jsonList(value(key)).whereType<String>().toList();

  List<T> objects<T>(String key, T Function(Map<String, dynamic>) fromJson) => [
    for (final value in _jsonList(this.value(key)))
      if (_jsonObject(value) case final object?) fromJson(object),
  ];
}

class PluginAuthorInfo {
  const PluginAuthorInfo({this.name = '', this.url = ''});

  final String name;
  final String url;

  bool get hasUrl => url.isNotEmpty;

  factory PluginAuthorInfo.fromJson(Object? json) {
    if (json is String) return PluginAuthorInfo(name: json);
    final author = _jsonObject(json);
    return PluginAuthorInfo(
      name: author?.string('name') ?? '',
      url: author?.string('url') ?? '',
    );
  }
}

class MarketplaceInstallInfo {
  const MarketplaceInstallInfo({
    this.marketplace = '',
    this.id = '',
    this.version = '',
    this.bundleIds = const [],
  });

  final String marketplace;
  final String id;
  final String version;
  final List<String> bundleIds;

  factory MarketplaceInstallInfo.fromJson(Map<String, dynamic> json) =>
      MarketplaceInstallInfo(
        marketplace: json.string('marketplace'),
        id: json.string('id'),
        version: json.string('version'),
        bundleIds: json.strings('bundleIds'),
      );
}

class PluginMcpVariable {
  const PluginMcpVariable({
    this.name = '',
    this.title = '',
    this.description = '',
    this.link = '',
    this.secret = false,
  });

  final String name;
  final String title;
  final String description;
  final String link;
  final bool secret;

  String get effectiveTitle => title.isNotEmpty ? title : name;

  factory PluginMcpVariable.fromJson(Map<String, dynamic> json) =>
      PluginMcpVariable(
        name: json.string('name'),
        title: json.string('title'),
        description: json.string('description'),
        link: json.string('link'),
        secret: json.flag('secret'),
      );
}

class PluginMcpServerInfo {
  const PluginMcpServerInfo({
    this.serverName = '',
    this.originalServerName = '',
    this.command = '',
    this.serverUrl = '',
    this.disabled = false,
    this.pluginAuthProvider = '',
    this.variables = const [],
  });

  final String serverName;
  final String originalServerName;
  final String command;
  final String serverUrl;
  final bool disabled;
  final String pluginAuthProvider;
  final List<PluginMcpVariable> variables;

  String get effectiveName =>
      serverName.isNotEmpty ? serverName : originalServerName;

  factory PluginMcpServerInfo.fromJson(Map<String, dynamic> json) =>
      PluginMcpServerInfo(
        serverName: json.string('serverName'),
        originalServerName: json.string('originalServerName'),
        command: json.string('command'),
        serverUrl: json.string('serverUrl', json.string('url')),
        disabled: json.flag('disabled'),
        pluginAuthProvider: json.string('pluginAuthProvider'),
        variables: json.objects('variables', PluginMcpVariable.fromJson),
      );
}

class PluginSkillInfo {
  const PluginSkillInfo({
    this.name = '',
    this.displayName = '',
    this.description = '',
    this.path = '',
    this.disableSlashCommand = false,
    this.content = '',
  });

  final String name;
  final String displayName;
  final String description;
  final String path;
  final bool disableSlashCommand;
  final String content;

  String get effectiveDisplayName =>
      displayName.isNotEmpty ? displayName : name;

  factory PluginSkillInfo.fromJson(Map<String, dynamic> json) =>
      PluginSkillInfo(
        name: json.string('name'),
        displayName: json.string('displayName'),
        description: json.string('description'),
        path: json.string('path'),
        disableSlashCommand: json.flag('disableSlashCommand'),
        content: json.string('content'),
      );
}

class PluginAgentInfo {
  const PluginAgentInfo({
    this.name = '',
    this.description = '',
    this.path = '',
  });

  final String name;
  final String description;
  final String path;

  factory PluginAgentInfo.fromJson(Map<String, dynamic> json) {
    final agent = json.object('agent') ?? const <String, dynamic>{};
    return PluginAgentInfo(
      name: agent.string('name', json.string('name')),
      description: agent.string('description', json.string('description')),
      path: json.string('path', agent.string('path')),
    );
  }
}

class PluginRuleInfo {
  const PluginRuleInfo({this.title = '', this.path = '', this.content = ''});

  final String title;
  final String path;
  final String content;

  factory PluginRuleInfo.fromJson(Map<String, dynamic> json) => PluginRuleInfo(
    title: json.string('title'),
    path: json.string('absolutePath', json.string('path')),
    content:
        json.object('textMemory')?.string('content', json.string('content')) ??
        json.string('content'),
  );
}

class SidecarUiViewInfo {
  const SidecarUiViewInfo({
    this.entrypoint = '',
    this.path = '',
    this.title = '',
    this.url = '',
    this.fileExtensions = const [],
    this.showInToolbar = false,
    this.hideFloatingComposer = false,
  });

  final String entrypoint;
  final String path;
  final String title;
  final String url;
  final List<String> fileExtensions;
  final bool showInToolbar;
  final bool hideFloatingComposer;

  bool get isAuxPane =>
      entrypoint.contains('AUX_PANE') || entrypoint == 'aux_pane';
  bool get isFullPane =>
      entrypoint.contains('FULL_PANE') || entrypoint == 'full_pane';
  bool get isSidebar =>
      entrypoint.contains('SIDEBAR') || entrypoint == 'sidebar';

  factory SidecarUiViewInfo.fromJson(Map<String, dynamic> json) =>
      SidecarUiViewInfo(
        entrypoint: json.string('entrypoint'),
        path: json.string('path'),
        title: json.string('title'),
        url: json.string('url'),
        fileExtensions: json.strings('fileExtensions'),
        showInToolbar: json.flag('showInToolbar'),
        hideFloatingComposer: json.flag('hideFloatingComposer'),
      );
}

class PluginSidecarInfo {
  const PluginSidecarInfo({
    this.sidecarId = '',
    this.displayName = '',
    this.description = '',
    this.hasWebUi = false,
    this.disabled = false,
    this.views = const [],
  });

  final String sidecarId;
  final String displayName;
  final String description;
  final bool hasWebUi;
  final bool disabled;
  final List<SidecarUiViewInfo> views;

  String get effectiveDisplayName =>
      displayName.isNotEmpty ? displayName : sidecarId;

  factory PluginSidecarInfo.fromJson(Map<String, dynamic> json) {
    final config = json.object('config') ?? json;
    final uiConfig =
        config.object('uiConfig') ?? json.object('uiConfig') ?? config;
    return PluginSidecarInfo(
      sidecarId: json.string('sidecarId'),
      displayName: config.string('displayName', uiConfig.string('displayName')),
      description: config.string('description'),
      hasWebUi: config.flag('hasWebUi'),
      disabled: config.flag('disabled'),
      views: uiConfig.objects('views', SidecarUiViewInfo.fromJson),
    );
  }
}

class PluginThemeInfo {
  const PluginThemeInfo({
    this.id = '',
    this.label = '',
    this.mode = '',
    this.primaryHex = '',
    this.backgroundHex = '',
    this.foregroundHex = '',
    this.sidebarHex = '',
    this.cardHex = '',
    this.primaryForegroundHex = '',
    this.codeForegroundHex = '',
    this.linkHex = '',
    this.successHex = '',
    this.warningHex = '',
    this.errorHex = '',
  });

  final String id;
  final String label;
  final String mode;
  final String primaryHex;
  final String backgroundHex;
  final String foregroundHex;
  final String sidebarHex;
  final String cardHex;
  final String primaryForegroundHex;
  final String codeForegroundHex;
  final String linkHex;
  final String successHex;
  final String warningHex;
  final String errorHex;

  int? get primaryArgb => parseHexColorArgb(primaryHex);
  int? get backgroundArgb => parseHexColorArgb(backgroundHex);
  int? get foregroundArgb => parseHexColorArgb(foregroundHex);
  int? get sidebarArgb => parseHexColorArgb(sidebarHex);
  int? get cardArgb => parseHexColorArgb(cardHex);
  int? get primaryForegroundArgb => parseHexColorArgb(primaryForegroundHex);
  int? get errorArgb => parseHexColorArgb(errorHex);

  factory PluginThemeInfo.fromJson(Map<String, dynamic> json) {
    final seeds = json.object('seeds') ?? const <String, dynamic>{};
    return PluginThemeInfo(
      id: json.string('id'),
      label: json.string('label'),
      mode: json.string('mode'),
      primaryHex: seeds.string('primary'),
      backgroundHex: seeds.string('background'),
      foregroundHex: seeds.string('foreground'),
      sidebarHex: seeds.string('sidebar'),
      cardHex: seeds.string('card'),
      primaryForegroundHex: seeds.string('primaryForeground'),
      codeForegroundHex: seeds.string('codeForeground'),
      linkHex: seeds.string('link'),
      successHex: seeds.string('success'),
      warningHex: seeds.string('warning'),
      errorHex: seeds.string('error'),
    );
  }
}

class PluginAccountInfo {
  const PluginAccountInfo({
    this.account = '',
    this.isAuthenticated = false,
    this.isDefault = false,
  });

  final String account;
  final bool isAuthenticated;
  final bool isDefault;

  factory PluginAccountInfo.fromJson(Map<String, dynamic> json) =>
      PluginAccountInfo(
        account: json.string('account'),
        isAuthenticated: json.flag('isAuthenticated'),
        isDefault: json.flag('isDefault'),
      );
}

class PluginKey {
  const PluginKey(this.scope, this.dirName);

  final String scope;
  final String dirName;

  static const String globalScope = 'global';
  static const String workspaceScope = 'workspace';
  static const String builtinScope = 'builtin';

  factory PluginKey.fromPlugin(PluginItem plugin) =>
      PluginKey(plugin.effectiveScope, plugin.effectiveDirName);

  String encode() => scope.isEmpty ? dirName : '$scope:$dirName';

  static PluginKey parse(String raw) {
    final trimmed = raw.trim();
    final sep = trimmed.indexOf(':');
    if (sep > 0) {
      final prefix = trimmed.substring(0, sep).toLowerCase();
      if (prefix == globalScope ||
          prefix == workspaceScope ||
          prefix == builtinScope) {
        return PluginKey(prefix, trimmed.substring(sep + 1));
      }
    }
    return PluginKey('', trimmed);
  }

  @override
  bool operator ==(Object other) =>
      other is PluginKey && other.scope == scope && other.dirName == dirName;

  @override
  int get hashCode => Object.hash(scope, dirName);

  @override
  String toString() => encode();
}

class PluginItem {
  const PluginItem({
    this.id = '',
    this.name = '',
    this.description = '',
    this.version = '',
    this.enabled = true,
    this.homepage = '',
    this.accountsCount = 0,
    this.dirName = '',
    this.displayName = '',
    this.runtimeVersion = '',
    this.path = '',
    this.readme = '',
    this.logo = '',
    this.isBuiltin = false,
    this.isGlobal = false,
    this.forceDisabled = false,
    this.disabledReason = '',
    this.customizationScope = '',
    this.author = const PluginAuthorInfo(),
    this.repository = '',
    this.suggestedPrompts = const [],
    this.skills = const [],
    this.agents = const [],
    this.rules = const [],
    this.mcpServers = const [],
    this.hasHooks = false,
    this.hooksJson = '',
    this.workflows = const [],
    this.sidecars = const [],
    this.themes = const [],
    this.authRequired = false,
    this.isAuthenticated = false,
    this.authorizeUri = '',
    this.connectUri = '',
    this.accounts = const [],
    this.installedFrom,
    this.bundleMembers = const [],
    this.userConfig = const {},
  });

  final String id;
  final String name;
  final String description;
  final String version;
  final bool enabled;
  final String homepage;
  final int accountsCount;
  final String dirName;
  final String displayName;
  final String runtimeVersion;
  final String path;
  final String readme;
  final String logo;
  final bool isBuiltin;
  final bool isGlobal;
  final bool forceDisabled;
  final String disabledReason;
  final String customizationScope;
  final PluginAuthorInfo author;
  final String repository;
  final List<String> suggestedPrompts;
  final List<PluginSkillInfo> skills;
  final List<PluginAgentInfo> agents;
  final List<PluginRuleInfo> rules;
  final List<PluginMcpServerInfo> mcpServers;
  final bool hasHooks;
  final String hooksJson;
  final List<String> workflows;
  final List<PluginSidecarInfo> sidecars;
  final List<PluginThemeInfo> themes;
  final bool authRequired;
  final bool isAuthenticated;
  final String authorizeUri;
  final String connectUri;
  final List<PluginAccountInfo> accounts;
  final MarketplaceInstallInfo? installedFrom;
  final List<String> bundleMembers;
  final Map<String, dynamic> userConfig;

  String get effectiveDirName =>
      dirName.isNotEmpty ? dirName : (id.isNotEmpty ? id : name);
  String get effectiveScope {
    if (isBuiltin) return PluginKey.builtinScope;
    final raw = customizationScope.trim().toLowerCase();
    if (raw.contains('builtin')) return PluginKey.builtinScope;
    if (raw.contains('workspace') || raw.contains('project') || raw == 'local') {
      return PluginKey.workspaceScope;
    }
    if (raw.contains('global') || raw == 'user') {
      return PluginKey.globalScope;
    }
    return isGlobal ? PluginKey.globalScope : PluginKey.workspaceScope;
  }

  PluginKey get pluginKey => PluginKey.fromPlugin(this);

  bool sameIdentity(PluginItem other) =>
      pluginKey == other.pluginKey &&
      (path.isEmpty || other.path.isEmpty || path == other.path);

  String get effectiveDisplayName =>
      displayName.isNotEmpty ? displayName : name;
  String get effectiveVersion => version.isNotEmpty ? version : runtimeVersion;
  String get catalogId => installedFrom?.id ?? '';
  int get effectiveAccountsCount =>
      accounts.isNotEmpty ? accounts.length : accountsCount;
  bool get isBundle => bundleMembers.isNotEmpty;
  bool get needsAuth => authRequired && !isAuthenticated;
  bool get hasMcpVariables =>
      mcpServers.any((server) => server.variables.isNotEmpty);

  String? get resolvedLogoFilePath {
    final relative = logo.replaceAll('\\', '/');
    if (path.trim().isEmpty ||
        relative.isEmpty ||
        relative.startsWith('/') ||
        relative.contains('://') ||
        RegExp(r'^[A-Za-z][A-Za-z0-9+.-]*:|[\x00-\x1f]').hasMatch(relative) ||
        !const {
          '.png',
          '.svg',
          '.jpg',
          '.jpeg',
          '.webp',
        }.contains(p.posix.extension(relative).toLowerCase())) {
      return null;
    }

    final root = path.replaceAll('\\', '/');
    final windows =
        RegExp(r'^[A-Za-z]:|^//').hasMatch(root) || path.contains('\\');
    if (windows &&
        relative
            .split('/')
            .any(
              (part) =>
                  part != '.' &&
                  part != '..' &&
                  (part.endsWith('.') ||
                      part.endsWith(' ') ||
                      part.contains(':')),
            )) {
      return null;
    }
    final normalizedRelative = p.posix.normalize(relative);
    if (normalizedRelative == '..' || normalizedRelative.startsWith('../')) {
      return null;
    }
    final context = windows ? p.windows : p.posix;
    final base = context.normalize(windows ? root.replaceAll('/', '\\') : root);
    final candidate = context.normalize(context.join(base, normalizedRelative));
    return context.isWithin(base, candidate)
        ? candidate.replaceAll('\\', '/')
        : null;
  }

  String get componentSummary => [
    if (skills.isNotEmpty)
      '${skills.length} ${skills.length == 1 ? 'skill' : 'skills'}',
    if (agents.isNotEmpty)
      '${agents.length} ${agents.length == 1 ? 'agent' : 'agents'}',
    if (rules.isNotEmpty)
      '${rules.length} ${rules.length == 1 ? 'rule' : 'rules'}',
    if (mcpServers.isNotEmpty) '${mcpServers.length} MCP',
    if (hasHooks) 'hooks',
    if (workflows.isNotEmpty)
      '${workflows.length} ${workflows.length == 1 ? 'workflow' : 'workflows'}',
    if (sidecars.isNotEmpty)
      '${sidecars.length} ${sidecars.length == 1 ? 'panel' : 'panels'}',
    if (themes.isNotEmpty)
      '${themes.length} ${themes.length == 1 ? 'theme' : 'themes'}',
  ].join(' · ');

  PluginItem copyWith({
    bool? enabled,
    bool? isAuthenticated,
    List<PluginAccountInfo>? accounts,
    Map<String, dynamic>? userConfig,
  }) => PluginItem(
    id: id,
    name: name,
    description: description,
    version: version,
    enabled: enabled ?? this.enabled,
    homepage: homepage,
    accountsCount: accounts?.length ?? accountsCount,
    dirName: dirName,
    displayName: displayName,
    runtimeVersion: runtimeVersion,
    path: path,
    readme: readme,
    logo: logo,
    isBuiltin: isBuiltin,
    isGlobal: isGlobal,
    forceDisabled: forceDisabled,
    disabledReason: disabledReason,
    customizationScope: customizationScope,
    author: author,
    repository: repository,
    suggestedPrompts: suggestedPrompts,
    skills: skills,
    agents: agents,
    rules: rules,
    mcpServers: mcpServers,
    hasHooks: hasHooks,
    hooksJson: hooksJson,
    workflows: workflows,
    sidecars: sidecars,
    themes: themes,
    authRequired: authRequired,
    isAuthenticated: isAuthenticated ?? this.isAuthenticated,
    authorizeUri: authorizeUri,
    connectUri: connectUri,
    accounts: accounts ?? this.accounts,
    installedFrom: installedFrom,
    bundleMembers: bundleMembers,
    userConfig: userConfig ?? this.userConfig,
  );

  factory PluginItem.fromJson(Map<String, dynamic> json) {
    final path = json.string('path');
    final segments = path
        .split(RegExp(r'[/\\]'))
        .where((part) => part.isNotEmpty);
    final dirName =
        segments.lastOrNull ?? json.string('id', json.string('name'));
    final hooksJson = json.string('hooksJson');
    final accounts = json.objects('accounts', PluginAccountInfo.fromJson);
    final installedFrom = json.object('installedFrom');
    final disabled = json.boolean('disabled');
    return PluginItem(
      id: json.string('id', dirName),
      name: json.string(
        'name',
        json.string('displayName', dirName.isEmpty ? 'Plugin' : dirName),
      ),
      description: json.string('description'),
      version: json.string('version'),
      enabled: disabled != null ? !disabled : (json.boolean('enabled') ?? true),
      homepage: json.string('homepage'),
      accountsCount: accounts.isNotEmpty
          ? accounts.length
          : parseInt64(json.value('accountsCount')),
      dirName: dirName,
      displayName: json.string('displayName'),
      runtimeVersion: json.string('runtimeVersion'),
      path: path,
      readme: json.string('readme'),
      logo: json.string('logo'),
      isBuiltin: json.flag('isBuiltin'),
      isGlobal: json.flag('isGlobal'),
      forceDisabled: json.flag('forceDisabled'),
      disabledReason: json.string('disabledReason'),
      customizationScope: json.string('customizationScope'),
      author: PluginAuthorInfo.fromJson(json.value('author')),
      repository: _repositoryUrl(json.value('repository')),
      suggestedPrompts: json
          .strings('suggestedPrompts')
          .map((prompt) => prompt.trim())
          .where((prompt) => prompt.isNotEmpty)
          .take(3)
          .toList(),
      skills: json.objects('skills', PluginSkillInfo.fromJson),
      agents: json.objects('agents', PluginAgentInfo.fromJson),
      rules: json.objects('rules', PluginRuleInfo.fromJson),
      mcpServers: json.objects('mcpServers', PluginMcpServerInfo.fromJson),
      hasHooks: json.flag('hasHooks') || hooksJson.trim().isNotEmpty,
      hooksJson: hooksJson,
      workflows: _jsonList(json.value('workflows'))
          .map((workflow) {
            final object = _jsonObject(workflow);
            return (object == null
                    ? _jsonText(workflow)
                    : object.string('name', object.string('displayName')))
                .trim();
          })
          .where((workflow) => workflow.isNotEmpty)
          .toList(),
      sidecars: json.objects('sidecars', PluginSidecarInfo.fromJson),
      themes: json.objects('themes', PluginThemeInfo.fromJson),
      authRequired: json.flag('authRequired'),
      isAuthenticated: json.flag('isAuthenticated'),
      authorizeUri: json.string('authorizeUri'),
      connectUri: json.string('connectUri'),
      accounts: accounts,
      installedFrom: installedFrom == null
          ? null
          : MarketplaceInstallInfo.fromJson(installedFrom),
      bundleMembers: json.strings('bundleMembers'),
      userConfig: json.object('userConfig') ?? const {},
    );
  }
}

class MarketplaceItem {
  const MarketplaceItem({
    this.id = '',
    this.marketplace = '',
    this.displayName = '',
    this.description = '',
    this.kind = 'plugin',
    this.logo = '',
    this.version = '',
    this.author = const PluginAuthorInfo(),
    this.homepage = '',
    this.repository = '',
    this.shelf = '',
    this.installCount = 0,
    this.userCount = 0,
    this.hasHooks = false,
    this.forceDisabled = false,
    this.disabledReason = '',
    this.memberIds = const [],
    this.bundleId = '',
  });

  final String id;
  final String marketplace;
  final String displayName;
  final String description;
  final String kind;
  final String logo;
  final String version;
  final PluginAuthorInfo author;
  final String homepage;
  final String repository;
  final String shelf;
  final int installCount;
  final int userCount;
  final bool hasHooks;
  final bool forceDisabled;
  final String disabledReason;
  final List<String> memberIds;
  final String bundleId;

  String get effectiveLogoUrl =>
      logo.startsWith('https://') || logo.startsWith('http://') ? logo : '';
  String get effectiveDocsUrl => homepage.isNotEmpty ? homepage : repository;

  factory MarketplaceItem.fromJson(Map<String, dynamic> json) {
    final id = json.string('id', json.string('catalogId', json.string('name')));
    final memberIds = json.strings('memberIds');
    final kind = json.string('kind');
    return MarketplaceItem(
      id: id,
      marketplace: json.string('marketplace'),
      displayName: json.string('displayName', json.string('name', id)),
      description: json.string('description'),
      kind: memberIds.isNotEmpty || kind == 'bundle'
          ? 'bundle'
          : json.object('skill') != null || kind == 'skill'
          ? 'skill'
          : 'plugin',
      logo: json.string('logo'),
      version: json.string('version'),
      author: PluginAuthorInfo.fromJson(json.value('author')),
      homepage: json.string('homepage'),
      repository: _repositoryUrl(json.value('repository')),
      shelf: json.string('shelf'),
      installCount: parseInt64(json.value('installCount')),
      userCount: parseInt64(json.value('userCount')),
      hasHooks: json.object('plugin')?.flag('hasHooks') ?? false,
      forceDisabled: json.flag('forceDisabled'),
      disabledReason: json.string('disabledReason'),
      memberIds: memberIds,
      bundleId: json.string('bundleId'),
    );
  }
}

class MarketplaceFeaturedCard {
  const MarketplaceFeaturedCard({
    this.id = '',
    this.eyebrow = '',
    this.displayName = '',
    this.description = '',
    this.memberIds = const [],
  });

  final String id;
  final String eyebrow;
  final String displayName;
  final String description;
  final List<String> memberIds;

  factory MarketplaceFeaturedCard.fromJson(Map<String, dynamic> json) =>
      MarketplaceFeaturedCard(
        id: json.string('id'),
        eyebrow: json.string('eyebrow'),
        displayName: json.string('displayName'),
        description: json.string('description'),
        memberIds: json.value('memberIds') is List
            ? json.strings('memberIds')
            : json.strings('customizationIds'),
      );
}

class MarketplaceShelfGroup {
  const MarketplaceShelfGroup({
    this.id = '',
    this.displayName = '',
    this.description = '',
    this.memberIds = const [],
    this.nextPageToken = '',
  });

  final String id;
  final String displayName;
  final String description;
  final List<String> memberIds;
  final String nextPageToken;

  factory MarketplaceShelfGroup.fromJson(Map<String, dynamic> json) =>
      MarketplaceShelfGroup(
        id: json.string('id'),
        displayName: json.string('displayName'),
        description: json.string('description'),
        memberIds: json.value('memberIds') is List
            ? json.strings('memberIds')
            : json.strings('customizationIds'),
        nextPageToken: json.string('nextPageToken'),
      );
}

class MarketplaceBundleInfo {
  const MarketplaceBundleInfo({
    this.marketplace = '',
    this.id = '',
    this.displayName = '',
    this.description = '',
    this.logo = '',
    this.repository = '',
    this.memberIds = const [],
    this.memberCount = 0,
  });

  final String marketplace;
  final String id;
  final String displayName;
  final String description;
  final String logo;
  final String repository;
  final List<String> memberIds;
  final int memberCount;

  factory MarketplaceBundleInfo.fromJson(Map<String, dynamic> json) =>
      MarketplaceBundleInfo(
        marketplace: json.string('marketplace'),
        id: json.string('id'),
        displayName: json.string('displayName'),
        description: json.string('description'),
        logo: json.string('logo'),
        repository: _repositoryUrl(json.value('repository')),
        memberIds: json.strings('memberIds'),
        memberCount: parseInt64(json.value('memberCount')),
      );
}

class MarketplacePluginUpdateInfo {
  const MarketplacePluginUpdateInfo({
    this.pluginId = '',
    this.installedVersion = '',
    this.customization,
    this.owningBundleNames = const [],
    this.addedMemberNames = const [],
    this.removedMemberNames = const [],
  });

  final String pluginId;
  final String installedVersion;
  final MarketplaceItem? customization;
  final List<String> owningBundleNames;
  final List<String> addedMemberNames;
  final List<String> removedMemberNames;

  String get latestVersion => customization?.version ?? '';
  String get displayName => customization?.displayName ?? pluginId;

  factory MarketplacePluginUpdateInfo.fromJson(Map<String, dynamic> json) {
    final customization = json.object('customization');
    return MarketplacePluginUpdateInfo(
      pluginId: json.string('pluginId'),
      installedVersion: json.string('installedVersion'),
      customization: customization == null
          ? null
          : MarketplaceItem.fromJson(customization),
      owningBundleNames: json.strings('owningBundleNames'),
      addedMemberNames: json.strings('addedMemberNames'),
      removedMemberNames: json.strings('removedMemberNames'),
    );
  }
}

class PluginAuthAccountInfo {
  const PluginAuthAccountInfo({
    this.accountId = '',
    this.alias = '',
    this.identity = '',
    this.needsAuth = false,
    this.needsAuthReason = '',
    this.isDefault = false,
    this.label = '',
    this.source = '',
    this.cannotBeDefault = false,
  });

  final String accountId;
  final String alias;
  final String identity;
  final bool needsAuth;
  final String needsAuthReason;
  final bool isDefault;
  final String label;
  final String source;
  final bool cannotBeDefault;

  String get displayLabel {
    if (label.isNotEmpty) return label;
    if (identity.isNotEmpty) return identity;
    return alias.isNotEmpty ? alias : accountId;
  }

  factory PluginAuthAccountInfo.fromJson(Map<String, dynamic> json) =>
      PluginAuthAccountInfo(
        accountId: json.string('accountId'),
        alias: json.string('alias'),
        identity: json.string('identity'),
        needsAuth: json.flag('needsAuth'),
        needsAuthReason: json.string('needsAuthReason'),
        isDefault: json.flag('isDefault'),
        label: json.string('label'),
        source: json.string('source'),
        cannotBeDefault: json.flag('cannotBeDefault'),
      );
}

class PluginAuthProviderInfo {
  const PluginAuthProviderInfo({
    this.plugin = '',
    this.provider = '',
    this.type = '',
    this.domains = const [],
    this.scopes = const [],
    this.storageKey = '',
    this.connected = false,
    this.identity = '',
    this.needsAuth = false,
    this.needsAuthReason = '',
    this.accounts = const [],
    this.signInPending = false,
    this.clis = const [],
    this.lastSignInError = '',
    this.optional = false,
    this.description = '',
    this.setupInstructions = '',
    this.setupUrl = '',
    this.keptOnServer = false,
    this.remotePluginId = '',
  });

  final String plugin;
  final String provider;
  final String type;
  final List<String> domains;
  final List<String> scopes;
  final String storageKey;
  final bool connected;
  final String identity;
  final bool needsAuth;
  final String needsAuthReason;
  final List<PluginAuthAccountInfo> accounts;
  final bool signInPending;
  final List<String> clis;
  final String lastSignInError;
  final bool optional;
  final String description;
  final String setupInstructions;
  final String setupUrl;
  final bool keptOnServer;
  final String remotePluginId;

  bool get isApiKeyOrSecret {
    final normalized = type.toLowerCase();
    return const [
      'api',
      'key',
      'secret',
      'token',
      'bearer',
    ].any(normalized.contains);
  }

  factory PluginAuthProviderInfo.fromJson(Map<String, dynamic> json) =>
      PluginAuthProviderInfo(
        plugin: json.string('plugin'),
        provider: json.string('provider'),
        type: json.string('type'),
        domains: json.strings('domains'),
        scopes: json.strings('scopes'),
        storageKey: json.string('storageKey'),
        connected: json.flag('connected'),
        identity: json.string('identity'),
        needsAuth: json.flag('needsAuth'),
        needsAuthReason: json.string('needsAuthReason'),
        accounts: json.objects('accounts', PluginAuthAccountInfo.fromJson),
        signInPending: json.flag('signInPending'),
        clis: json.strings('clis'),
        lastSignInError: json.string('lastSignInError'),
        optional: json.flag('optional'),
        description: json.string('description'),
        setupInstructions: json.string('setupInstructions'),
        setupUrl: json.string('setupUrl'),
        keptOnServer: json.flag('keptOnServer'),
        remotePluginId: json.string('remotePluginId'),
      );
}

class PluginPermissionGrantInfo {
  const PluginPermissionGrantInfo({
    this.grant = '',
    this.pluginId = '',
    this.plugin = '',
    this.description = '',
    this.action = '',
    this.actionLabel = '',
    this.resourceName = '',
    this.anyResource = false,
    this.scope = '',
    this.projectId = '',
    this.projectName = '',
  });

  final String grant;
  final String pluginId;
  final String plugin;
  final String description;
  final String action;
  final String actionLabel;
  final String resourceName;
  final bool anyResource;
  final String scope;
  final String projectId;
  final String projectName;

  String get shortScope => switch (scope) {
    'PLUGIN_PERMISSION_GRANT_SCOPE_GLOBAL' || 'GLOBAL' => 'Global',
    'PLUGIN_PERMISSION_GRANT_SCOPE_PROJECT' || 'PROJECT' => 'Project',
    'PLUGIN_PERMISSION_GRANT_SCOPE_DEFAULT' || 'DEFAULT' => 'Default',
    _ => scope,
  };

  factory PluginPermissionGrantInfo.fromJson(Map<String, dynamic> json) =>
      PluginPermissionGrantInfo(
        grant: json.string('grant'),
        pluginId: json.string('pluginId'),
        plugin: json.string('plugin'),
        description: json.string('description'),
        action: json.string('action'),
        actionLabel: json.string('actionLabel'),
        resourceName: json.string('resourceName'),
        anyResource: json.flag('anyResource'),
        scope: json.string('scope'),
        projectId: json.string('projectId'),
        projectName: json.string('projectName'),
      );
}

class SidecarStatusItem {
  const SidecarStatusItem({
    this.sidecarId = '',
    this.displayName = '',
    this.description = '',
    this.status = '',
    this.lastError = '',
    this.startTimeMs = 0,
    this.webPort = 0,
    this.baseUrl = '',
    this.hasWebUi = false,
    this.enabled = false,
    this.isBundled = false,
    this.pluginPath = '',
    this.views = const [],
  });

  final String sidecarId;
  final String displayName;
  final String description;
  final String status;
  final String lastError;
  final int startTimeMs;
  final int webPort;
  final String baseUrl;
  final bool hasWebUi;
  final bool enabled;
  final bool isBundled;
  final String pluginPath;
  final List<SidecarUiViewInfo> views;

  String get effectiveDisplayName =>
      displayName.isNotEmpty ? displayName : sidecarId;
  bool get isRunning => status.toUpperCase().contains('RUNNING');
  bool get isErrored => status.toUpperCase().contains('ERROR');
  String get shortStatus {
    final cleaned = status.replaceFirst(
      RegExp(r'^SIDECAR_STATUS_', caseSensitive: false),
      '',
    );
    return switch (cleaned.toUpperCase()) {
      'RUNNING' => 'Running',
      'STOPPED' => 'Stopped',
      'STARTING' => 'Starting',
      'ERRORED' => 'Errored',
      'BACKOFF' => 'Backoff',
      _ => cleaned.replaceAll('_', ' '),
    };
  }

  bool get hasAuxPaneView => views.any((view) => view.isAuxPane);

  String? resolvedViewUrl([String viewPath = '/']) {
    var base = Uri.tryParse(baseUrl);
    if (base == null ||
        !{'http', 'https'}.contains(base.scheme) ||
        base.host.isEmpty) {
      base = webPort > 0 ? Uri.tryParse('http://127.0.0.1:$webPort') : null;
    }
    if (base == null) return null;
    final view = Uri.tryParse(viewPath);
    if (view == null || view.hasAuthority || view.hasScheme) return null;
    final path = '${base.path}/${view.path}'.replaceAll(RegExp(r'/+'), '/');
    return base
        .replace(
          path: path,
          query: view.hasQuery ? view.query : null,
          fragment: view.hasFragment ? view.fragment : null,
        )
        .toString();
  }

  factory SidecarStatusItem.fromJson(Map<String, dynamic> json) {
    final config = json.object('config') ?? json;
    final uiConfig =
        json.object('uiConfig') ?? config.object('uiConfig') ?? json;
    final userConfig = json.object('userConfig');
    return SidecarStatusItem(
      sidecarId: json.string('sidecarId'),
      displayName: config.string(
        'displayName',
        uiConfig.string('displayName', json.string('displayName')),
      ),
      description: config.string('description', json.string('description')),
      status: json.string('status'),
      lastError: json.string('lastError'),
      startTimeMs: parseInt64(json.value('startTimeMs')),
      webPort: parseInt64(json.value('webPort')),
      baseUrl: json.string('baseUrl'),
      hasWebUi: config.boolean('hasWebUi') ?? json.flag('hasWebUi'),
      enabled:
          userConfig?.boolean('enabled') ??
          json.boolean('enabled') ??
          !config.flag('disabled'),
      isBundled: json.flag('isBundled'),
      pluginPath: json.string('pluginPath'),
      views: uiConfig.objects('views', SidecarUiViewInfo.fromJson),
    );
  }
}

class McpAppEntrypointInfo {
  const McpAppEntrypointInfo({
    this.type = '',
    this.title = '',
    this.fileExtensions = const [],
    this.hideFloatingComposer = false,
  });

  final String type;
  final String title;
  final List<String> fileExtensions;
  final bool hideFloatingComposer;

  bool get isAuxPane =>
      type.contains('AUX_PANE') || type.toLowerCase() == 'aux_pane';
  bool get isGlobal =>
      type.contains('GLOBAL') || type.toLowerCase() == 'global';

  factory McpAppEntrypointInfo.fromJson(Map<String, dynamic> json) =>
      McpAppEntrypointInfo(
        type: json.string('type'),
        title: json.string('title'),
        fileExtensions: json.strings('fileExtensions'),
        hideFloatingComposer: json.flag('hideFloatingComposer'),
      );
}

class McpAppViewInfo {
  const McpAppViewInfo({
    this.resourceUri = '',
    this.callToolResultJson = '',
    this.entrypoints = const [],
  });

  final String resourceUri;
  final String callToolResultJson;
  final List<McpAppEntrypointInfo> entrypoints;

  bool get hasAuxPaneEntrypoint => entrypoints.any((entry) => entry.isAuxPane);
  String get auxPaneTitle =>
      entrypoints.where((entry) => entry.isAuxPane).firstOrNull?.title ?? '';

  Map<String, dynamic>? get parsedResult {
    if (callToolResultJson.trim().isEmpty) return null;
    try {
      return _jsonObject(jsonDecode(callToolResultJson));
    } on FormatException catch (error) {
      reportCaughtError('MCP_APP_RESULT', error.message, null, 'DEBUG');
      return null;
    }
  }

  Map<String, dynamic>? get structuredContent =>
      parsedResult?.object('structuredContent');

  String get textContent =>
      _jsonList(parsedResult?['content'])
          .map((item) => _jsonObject(item)?.string('text') ?? '')
          .where((text) => text.isNotEmpty)
          .join('\n');

  factory McpAppViewInfo.fromJson(Map<String, dynamic> json) => McpAppViewInfo(
    resourceUri: json.string('resourceUri'),
    callToolResultJson: jsonString(json.value('callToolResultJson')),
    entrypoints: json.objects('entrypoints', McpAppEntrypointInfo.fromJson),
  );
}

class NativeMemoryItem {
  const NativeMemoryItem({
    required this.id,
    this.title = '',
    this.scope = '',
    this.path = '',
    this.content = '',
    this.summary = '',
  });

  final String id;
  final String title;
  final String scope;
  final String path;
  final String content;
  final String summary;

  String get displayTitle =>
      title.isNotEmpty ? title : (path.isNotEmpty ? path : id);

  factory NativeMemoryItem.fromJson(Map<String, dynamic> json) =>
      NativeMemoryItem(
        id: json.string('id', json.string('memoryId', json.string('name'))),
        title: json.string('title', json.string('name')),
        scope: json.string('scope'),
        path: json.string('path', json.string('uri')),
        content: json.string('content'),
        summary: json.string('summary', json.string('description')),
      );
}

class NativeMemoriesResult {
  const NativeMemoriesResult({
    this.available = false,
    this.yieldedToPlugin = false,
    this.memories = const [],
  });

  final bool available;
  final bool yieldedToPlugin;
  final List<NativeMemoryItem> memories;

  factory NativeMemoriesResult.fromJson(Map<String, dynamic> json) {
    final raw =
        (json['memories'] ?? json['items'] ?? json['entries']) as List<dynamic>? ??
        const [];
    return NativeMemoriesResult(
      available: json['available'] == true || raw.isNotEmpty,
      yieldedToPlugin: json.flag('yieldedToPlugin'),
      memories: List<NativeMemoryItem>.unmodifiable(
        raw.whereType<Map<String, dynamic>>().map(NativeMemoryItem.fromJson),
      ),
    );
  }
}

class CustomizationPathsFile {
  const CustomizationPathsFile({
    required this.filePath,
    this.paths = const [],
  });

  final String filePath;
  final List<String> paths;

  factory CustomizationPathsFile.fromJson(Map<String, dynamic> json) {
    final value = json['value'];
    final rawPaths = (json['paths'] ??
            (value is Map ? value['paths'] : null) ??
            (value is List ? value : null))
        as List<dynamic>? ??
        const [];
    return CustomizationPathsFile(
      filePath: json.string('filePath', json.string('key', json.string('path'))),
      paths: List<String>.unmodifiable(
        rawPaths.map((e) => e.toString().trim()).where((s) => s.isNotEmpty),
      ),
    );
  }
}

class BuildWithGooglePluginInfo {
  const BuildWithGooglePluginInfo({
    required this.id,
    this.name = '',
    this.description = '',
    this.installed = false,
  });

  final String id;
  final String name;
  final String description;
  final bool installed;

  String get displayName => name.isNotEmpty ? name : id;

  factory BuildWithGooglePluginInfo.fromJson(Map<String, dynamic> json) =>
      BuildWithGooglePluginInfo(
        id: json.string('pluginId', json.string('uid', json.string('id'))),
        name: json.string('displayName', json.string('name')),
        description: json.string('description'),
        installed: json.flag('installed'),
      );
}

class CommandPluginResolution {
  const CommandPluginResolution({
    this.pluginId = '',
    this.pluginName = '',
    this.command = '',
  });

  final String pluginId;
  final String pluginName;
  final String command;

  bool get hasMatch => pluginId.isNotEmpty || pluginName.isNotEmpty;

  factory CommandPluginResolution.fromJson(Map<String, dynamic> json) {
    final plugin = json.object('plugin');
    return CommandPluginResolution(
      pluginId: json.string('pluginId', plugin?.string('id') ?? ''),
      pluginName: json.string('pluginName', plugin?.string('name') ?? ''),
      command: json.string('command', json.string('commandLine')),
    );
  }
}

class OnboardingPersona {
  const OnboardingPersona({
    this.id = '',
    required this.displayName,
    this.description = '',
    this.skin = '',
    this.suggestions = const [],
  });

  final String id;
  final String displayName;
  final String description;
  final String skin;
  final List<String> suggestions;

  factory OnboardingPersona.fromJson(Map<String, dynamic> json) {
    final rawSuggestions = json['suggestions'] as List<dynamic>? ?? const [];
    final suggestions = <String>[];
    for (final s in rawSuggestions) {
      if (s is String && s.trim().isNotEmpty) {
        suggestions.add(s.trim());
      } else if (s is Map) {
        final text = (s['prompt'] ?? s['text'] ?? s['title'] ?? '')
            .toString()
            .trim();
        if (text.isNotEmpty) suggestions.add(text);
      }
    }
    return OnboardingPersona(
      id: json.string('id', json.string('personaId')),
      displayName: json.string('displayName', json.string('name')),
      description: json.string('description'),
      skin: json.string('skin'),
      suggestions: List<String>.unmodifiable(suggestions),
    );
  }
}

class OnboardingPersonasResult {
  const OnboardingPersonasResult({
    this.personas = const [],
    this.customPersona,
  });

  final List<OnboardingPersona> personas;
  final OnboardingPersona? customPersona;

  factory OnboardingPersonasResult.fromJson(Map<String, dynamic> json) {
    final raw = json['personas'] as List<dynamic>? ?? const [];
    final customRaw = json.object('customPersona');
    return OnboardingPersonasResult(
      personas: List<OnboardingPersona>.unmodifiable(
        raw
            .whereType<Map<String, dynamic>>()
            .map(OnboardingPersona.fromJson)
            .where((p) => p.displayName.isNotEmpty),
      ),
      customPersona: customRaw != null
          ? OnboardingPersona.fromJson(customRaw)
          : null,
    );
  }
}
