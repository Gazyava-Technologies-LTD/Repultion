import 'dart:convert';

import 'package:cryptography/cryptography.dart';

const String kMemrovaProtocolVersion = '1';
const String kMemrovaClientVersion = '0.1.0-alpha.0';

final RegExp _projectIdRe = RegExp(r'^[a-z0-9][a-z0-9_-]{0,63}$');
final RegExp _pairingCodeRe = RegExp(r'^[a-f0-9]{16}\.[\w-]{32}$');
final RegExp _deviceNameRe = RegExp(r'^[\p{L}\p{N} ._-]{1,64}$', unicode: true);
final RegExp _idRe = RegExp(r'^[A-Za-z0-9._:-]{1,128}$');
final RegExp _headRe = RegExp(r'^[a-f0-9]{7,64}$', caseSensitive: false);

/// Validates and normalizes a Memrova server endpoint matching
/// `packages/core/protocol.ts#endpoint`: only `https://` or loopback
/// `http://127.0.0.1` / `http://[::1]`, with no userinfo, path, query, or hash.
String normalizeMemrovaEndpoint(String input) {
  final trimmed = input.trim();
  if (trimmed.isEmpty) {
    throw const FormatException('Server URL is required.');
  }
  final uri = Uri.tryParse(trimmed);
  if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
    throw const FormatException('Enter a valid URL (HTTPS or loopback HTTP).');
  }
  if (uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment ||
      (uri.path.isNotEmpty && uri.path != '/')) {
    throw const FormatException(
      'Server URL must be an origin without path, query, or credentials.',
    );
  }
  final scheme = uri.scheme.toLowerCase();
  final host = uri.host.toLowerCase();
  final isLoopback = host == '127.0.0.1' || host == '::1' || host == '[::1]';
  if (scheme != 'https' && !(scheme == 'http' && isLoopback)) {
    throw const FormatException(
      'Use HTTPS or a loopback HTTP address (127.0.0.1 or [::1]).',
    );
  }
  final hostFormatted = host.contains(':') && !host.startsWith('[')
      ? '[$host]'
      : host;
  final portPart = uri.hasPort ? ':${uri.port}' : '';
  return '$scheme://$hostFormatted$portPart';
}

bool isValidMemrovaProjectId(String value) => _projectIdRe.hasMatch(value);

bool isValidMemrovaPairingCode(String value) =>
    _pairingCodeRe.hasMatch(value.trim());

String sanitizeMemrovaDeviceName(String raw) {
  final cleaned = raw
      .trim()
      .replaceAll(RegExp(r'[^\p{L}\p{N} ._-]+', unicode: true), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (cleaned.isEmpty) return 'Repultion';
  final capped = cleaned.length > 64 ? cleaned.substring(0, 64).trim() : cleaned;
  return _deviceNameRe.hasMatch(capped) ? capped : 'Repultion';
}

String suggestMemrovaProjectId(String raw) {
  final slug = raw
      .trim()
      .toLowerCase()
      .replaceAll(RegExp(r'[^a-z0-9_-]+'), '-')
      .replaceAll(RegExp(r'-{2,}'), '-')
      .replaceAll(RegExp(r'^[^a-z0-9]+'), '')
      .replaceAll(RegExp(r'[-_]+$'), '');
  if (slug.isEmpty) return 'project';
  return slug.length > 64 ? slug.substring(0, 64) : slug;
}

String sanitizeMemrovaId(String raw, {String fallback = 'item'}) {
  final cleaned = raw.trim().replaceAll(RegExp(r'[^A-Za-z0-9._:-]+'), '-');
  if (cleaned.isEmpty) return fallback;
  final capped = cleaned.length > 128 ? cleaned.substring(0, 128) : cleaned;
  return _idRe.hasMatch(capped) ? capped : fallback;
}

bool isValidGitHead(String? value) =>
    value != null && _headRe.hasMatch(value.trim());

/// Computes a lowercase 64-char SHA-256 hex digest using `package:cryptography`.
Future<String> memrovaSha256Hex(String input) async {
  final digest = await Sha256().hash(utf8.encode(input));
  final buf = StringBuffer();
  for (final b in digest.bytes) {
    buf.write(b.toRadixString(16).padLeft(2, '0'));
  }
  return buf.toString();
}

final RegExp _scpRemoteRe = RegExp(
  r'^(?:[^@/\s]+@)?([A-Za-z0-9.-]+):([^\s?#]+)(?:[?#].*)?$',
);

/// Strips embedded credentials (userinfo), query strings, and fragments from a
/// Git remote URL before sending it to Memrova. Returns `null` for unsupported,
/// local (`file://`), or unparseable remotes so credentials cannot leak.
String? sanitizeMemrovaGitRemote(String? raw) {
  if (raw == null) return null;
  final trimmed = raw.replaceAll('\u0000', '').trim();
  if (trimmed.isEmpty) return null;

  if (RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]*://').hasMatch(trimmed)) {
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) return null;
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'https' &&
        scheme != 'http' &&
        scheme != 'ssh' &&
        scheme != 'git') {
      return null;
    }
    final clean = Uri(
      scheme: scheme,
      host: uri.host,
      port: uri.hasPort ? uri.port : null,
      path: uri.path,
    ).toString();
    final redacted = redactMemrovaText(clean, maxLength: 512);
    return redacted.isEmpty ? null : redacted;
  }

  final scp = _scpRemoteRe.firstMatch(trimmed);
  if (scp != null) {
    final host = scp.group(1)!.trim();
    final rawPath = scp.group(2)!.trim();
    if (host.isEmpty || rawPath.isEmpty) return null;
    final normalizedPath = rawPath.startsWith('/')
        ? rawPath.substring(1)
        : rawPath;
    final clean = 'ssh://$host/$normalizedPath';
    final redacted = redactMemrovaText(clean, maxLength: 512);
    return redacted.isEmpty ? null : redacted;
  }

  return null;
}

final List<(RegExp, String Function(Match))> _memrovaRedactionRules = [
  (
    RegExp(
      r'-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----',
    ),
    (_) => '[REDACTED_PRIVATE_KEY]',
  ),
  (
    RegExp(
      r'\bBearer[ \t]+[A-Za-z0-9._~+/=-]{8,}',
      caseSensitive: false,
    ),
    (_) => 'Bearer [REDACTED]',
  ),
  (RegExp(r'\bAIza[0-9A-Za-z\-_]{20,}'), (_) => '[REDACTED_API_KEY]'),
  (RegExp(r'\bya29\.[A-Za-z0-9._~+/=-]{12,}'), (_) => '[REDACTED_TOKEN]'),
  (RegExp(r'\b1//0[A-Za-z0-9._~+/=-]{12,}'), (_) => '[REDACTED_TOKEN]'),
  (
    RegExp(r'\b(?:gh[pousr]_[A-Za-z0-9_]{12,}|github_pat_[A-Za-z0-9_]{16,})'),
    (_) => '[REDACTED_TOKEN]',
  ),
  (RegExp(r'\bsk-[A-Za-z0-9_-]{16,}'), (_) => '[REDACTED_API_KEY]'),
  (RegExp(r'\bAKIA[0-9A-Z]{16}\b'), (_) => '[REDACTED_AWS_KEY]'),
  // Quoted key/value pairs (JSON, JS/TS objects, YAML, .env):
  // e.g. {"password":"example-value-123"}, "client_secret": "abc", password="xyz"
  (
    RegExp(
      r'''(["']?\b(?:api[_-]?key|access[_-]?token|refresh[_-]?token|auth[_-]?token|id[_-]?token|client[_-]?secret|private[_-]?key|password|passwd|secret|token)\b["']?[ \t]*[:=][ \t]*)(["'])((?:\\.|(?!\2)[^\\\r\n]){3,})\2''',
      caseSensitive: false,
    ),
    (m) {
      final value = m.group(3) ?? '';
      if (value == '[REDACTED]' || value.startsWith('[REDACTED_')) {
        return m.group(0)!;
      }
      final quote = m.group(2) ?? '"';
      return '${m.group(1) ?? ''}$quote[REDACTED]$quote';
    },
  ),
  // Unquoted key/value pairs (CLI flags, .env, YAML, logs):
  // e.g. password=MySecret123, api_key: sk_live_xyz
  (
    RegExp(
      r'''(["']?\b(?:api[_-]?key|access[_-]?token|refresh[_-]?token|auth[_-]?token|id[_-]?token|client[_-]?secret|private[_-]?key|password|passwd|secret|token)\b["']?[ \t]*[:=][ \t]*)(?!\[REDACTED(?:_[A-Z_]+)?\])(?!(?:null|true|false)\b)([^\s"'`,;}\]]{3,})''',
      caseSensitive: false,
    ),
    (m) => '${m.group(1) ?? ''}[REDACTED]',
  ),
];

/// Best-effort heuristic redaction of common credential patterns (PEM private
/// keys, Bearer/OAuth/provider tokens, and structured quoted/unquoted key-value
/// pairs such as JSON/YAML/`.env`) plus null bytes before sending text to
/// Memrova.
///
/// This helper is idempotent (`redactMemrovaText(redactMemrovaText(s)) == ...`)
/// to satisfy Memrova's `redact(text) === text` server-side invariant, but as a
/// pattern-based heuristic it cannot guarantee detecting arbitrary unstructured
/// secrets.
String redactMemrovaText(String input, {int maxLength = 65000}) {
  var out = input.replaceAll('\u0000', '');
  for (final (pattern, replacer) in _memrovaRedactionRules) {
    out = out.replaceAllMapped(pattern, replacer);
  }
  out = out.trim();
  if (out.length > maxLength) {
    out = out.substring(0, maxLength);
  }
  return out;
}

class MemrovaApiException implements Exception {
  const MemrovaApiException({
    required this.statusCode,
    required this.code,
    this.message,
    this.requestId,
    this.retryable = false,
  });

  final int statusCode;
  final String code;
  final String? message;
  final String? requestId;
  final bool retryable;

  @override
  String toString() {
    final detail = (message != null && message!.trim().isNotEmpty)
        ? message!.trim()
        : code;
    return 'Memrova HTTP $statusCode ($code): $detail';
  }
}

class MemrovaCapabilities {
  const MemrovaCapabilities({
    required this.protocol,
    required this.fts5,
    this.vectorVersion,
    this.features = const [],
  });

  final String protocol;
  final bool fts5;
  final String? vectorVersion;
  final List<String> features;

  bool get supportsHybrid => vectorVersion != null && vectorVersion!.isNotEmpty;

  factory MemrovaCapabilities.fromJson(Map<String, dynamic> json) =>
      MemrovaCapabilities(
        protocol: json['protocol']?.toString() ?? '1',
        fts5: json['fts5'] == true,
        vectorVersion: json['vectorVersion']?.toString(),
        features: (json['features'] as List<dynamic>? ?? const [])
            .map((e) => e.toString())
            .toList(),
      );
}

class MemrovaGrant {
  const MemrovaGrant({required this.id, required this.token});

  final String id;
  final String token;

  factory MemrovaGrant.fromJson(Map<String, dynamic> json) => MemrovaGrant(
        id: json['id']?.toString() ?? '',
        token: json['token']?.toString() ?? '',
      );
}

class MemrovaContextReason {
  const MemrovaContextReason({
    required this.entityId,
    required this.revision,
    required this.reason,
  });

  final String entityId;
  final int revision;
  final String reason;

  factory MemrovaContextReason.fromJson(Map<String, dynamic> json) =>
      MemrovaContextReason(
        entityId: json['entity_id']?.toString() ?? '',
        revision: (json['revision'] as num?)?.toInt() ?? 1,
        reason: json['reason']?.toString() ?? '',
      );
}

class MemrovaContextPacket {
  const MemrovaContextPacket({
    required this.contextId,
    required this.preparedAt,
    required this.state,
    required this.mode,
    required this.budget,
    required this.estimatedTokens,
    required this.text,
    this.warnings = const [],
    this.included = const [],
    this.skipped = const [],
  });

  final String contextId;
  final String preparedAt;
  final String state; // choose | resume | no-task
  final String mode; // recent | fts5 | hybrid
  final int budget;
  final int estimatedTokens;
  final String text;
  final List<String> warnings;
  final List<MemrovaContextReason> included;
  final List<MemrovaContextReason> skipped;

  factory MemrovaContextPacket.fromJson(Map<String, dynamic> json) =>
      MemrovaContextPacket(
        contextId: json['context_id']?.toString() ?? '',
        preparedAt: json['prepared_at']?.toString() ?? '',
        state: json['state']?.toString() ?? 'no-task',
        mode: json['mode']?.toString() ?? 'recent',
        budget: (json['budget'] as num?)?.toInt() ?? 0,
        estimatedTokens: (json['estimated_tokens'] as num?)?.toInt() ?? 0,
        text: json['text']?.toString() ?? '',
        warnings: (json['warnings'] as List<dynamic>? ?? const [])
            .map((e) => e.toString())
            .toList(),
        included: (json['included'] as List<dynamic>? ?? const [])
            .whereType<Map<String, dynamic>>()
            .map(MemrovaContextReason.fromJson)
            .toList(),
        skipped: (json['skipped'] as List<dynamic>? ?? const [])
            .whereType<Map<String, dynamic>>()
            .map(MemrovaContextReason.fromJson)
            .toList(),
      );
}

class MemrovaHandoffRecord {
  const MemrovaHandoffRecord({
    required this.entityId,
    required this.revision,
    required this.taskId,
    required this.branch,
    required this.goal,
    required this.next,
    this.done = const [],
    this.pending = const [],
    this.failedAttempts = const [],
    this.dirtyPaths = const [],
    this.sources = const [],
    this.lifecycle,
    this.updatedAt,
  });

  final String entityId;
  final int revision;
  final String taskId;
  final String branch;
  final String goal;
  final String next;
  final List<String> done;
  final List<String> pending;
  final List<String> failedAttempts;
  final List<String> dirtyPaths;
  final List<String> sources;
  final String? lifecycle;
  final String? updatedAt;

  factory MemrovaHandoffRecord.fromJson(Map<String, dynamic> json) {
    final payload = json['payload'] is Map<String, dynamic>
        ? json['payload'] as Map<String, dynamic>
        : json;
    List<String> strList(Object? v) =>
        (v as List<dynamic>? ?? const []).map((e) => e.toString()).toList();
    return MemrovaHandoffRecord(
      entityId:
          json['entity_id']?.toString() ?? payload['task_id']?.toString() ?? '',
      revision: (json['revision'] as num?)?.toInt() ?? 1,
      taskId: payload['task_id']?.toString() ?? '',
      branch: payload['branch']?.toString() ?? '',
      goal: payload['goal']?.toString() ?? '',
      next: payload['next']?.toString() ?? '',
      done: strList(payload['done']),
      pending: strList(payload['pending']),
      failedAttempts: strList(payload['failed_attempts']),
      dirtyPaths: strList(payload['dirty_paths']),
      sources: strList(payload['sources']),
      lifecycle: payload['lifecycle']?.toString(),
      updatedAt:
          payload['updated_at']?.toString() ?? json['created_at']?.toString(),
    );
  }
}

class MemrovaMemoryHit {
  const MemrovaMemoryHit({
    required this.entityId,
    required this.revision,
    required this.kind,
    required this.status,
    required this.body,
    required this.score,
    this.branch,
    this.reasons = const [],
  });

  final String entityId;
  final int revision;
  final String kind;
  final String status;
  final String body;
  final double score;
  final String? branch;
  final List<String> reasons;

  factory MemrovaMemoryHit.fromJson(Map<String, dynamic> json) {
    final payload = json['payload'] is Map<String, dynamic>
        ? json['payload'] as Map<String, dynamic>
        : const <String, dynamic>{};
    return MemrovaMemoryHit(
      entityId: json['entity_id']?.toString() ?? '',
      revision: (json['revision'] as num?)?.toInt() ?? 1,
      kind: payload['kind']?.toString() ?? 'fact',
      status: payload['status']?.toString() ?? 'observed',
      body: payload['body']?.toString() ?? '',
      score: (json['score'] as num?)?.toDouble() ?? 0.0,
      branch: payload['branch']?.toString(),
      reasons: (json['reasons'] as List<dynamic>? ?? const [])
          .map((e) => e.toString())
          .toList(),
    );
  }
}

class MemrovaMessageHit {
  const MemrovaMessageHit({
    required this.id,
    required this.conversationId,
    required this.seq,
    required this.redactedText,
  });

  final String id;
  final String conversationId;
  final int seq;
  final String redactedText;

  factory MemrovaMessageHit.fromJson(Map<String, dynamic> json) =>
      MemrovaMessageHit(
        id: json['id']?.toString() ?? '',
        conversationId: json['conversation_id']?.toString() ?? '',
        seq: (json['seq'] as num?)?.toInt() ?? 0,
        redactedText: json['redacted_text']?.toString() ?? '',
      );
}

class MemrovaSearchResult {
  const MemrovaSearchResult({
    required this.mode,
    this.fallback,
    this.memories = const [],
    this.messages = const [],
  });

  final String mode;
  final String? fallback;
  final List<MemrovaMemoryHit> memories;
  final List<MemrovaMessageHit> messages;

  factory MemrovaSearchResult.fromJson(Map<String, dynamic> json) {
    final memMap = json['memories'] is Map<String, dynamic>
        ? json['memories'] as Map<String, dynamic>
        : const <String, dynamic>{};
    return MemrovaSearchResult(
      mode: memMap['mode']?.toString() ?? 'recent',
      fallback: memMap['fallback']?.toString(),
      memories: (memMap['hits'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(MemrovaMemoryHit.fromJson)
          .toList(),
      messages: (json['messages'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(MemrovaMessageHit.fromJson)
          .toList(),
    );
  }
}

class MemrovaSyncPullPage {
  const MemrovaSyncPullPage({
    required this.stream,
    required this.epoch,
    required this.cursor,
    required this.barrier,
    required this.more,
  });

  final String stream;
  final String epoch;
  final String cursor;
  final String barrier;
  final bool more;

  factory MemrovaSyncPullPage.fromJson(Map<String, dynamic> json) =>
      MemrovaSyncPullPage(
        stream: json['stream']?.toString() ?? '',
        epoch: json['epoch']?.toString() ?? '',
        cursor: json['cursor']?.toString() ?? '',
        barrier: json['barrier']?.toString() ?? '',
        more: json['more'] == true,
      );
}

class MemrovaPushReceipt {
  const MemrovaPushReceipt({
    required this.opId,
    required this.outcome,
    this.revision,
    this.serverSeq,
    this.code,
  });

  final String opId;
  final String outcome;
  final int? revision;
  final int? serverSeq;
  final String? code;

  bool get isAccepted => outcome == 'applied' || outcome == 'duplicate';

  factory MemrovaPushReceipt.fromJson(Map<String, dynamic> json) =>
      MemrovaPushReceipt(
        opId: json['op_id']?.toString() ?? '',
        outcome: json['outcome']?.toString() ?? 'rejected',
        revision: (json['revision'] as num?)?.toInt(),
        serverSeq: (json['server_seq'] as num?)?.toInt(),
        code: json['code']?.toString(),
      );
}
