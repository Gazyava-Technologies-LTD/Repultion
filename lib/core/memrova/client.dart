import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'models.dart';

typedef MemrovaHttpClientFactory = HttpClient Function();

/// Minimal HTTP client implementing Memrova's `/v1` API contract 1:1 with
/// `packages/sdk/index.ts` (protocol header, Bearer auth, no redirects, bounded
/// timeouts, structured errors).
class MemrovaHttpClient {
  MemrovaHttpClient({
    required String baseUrl,
    this.token = '',
    MemrovaHttpClientFactory? clientFactory,
    this.timeout = const Duration(seconds: 15),
  }) : baseUrl = normalizeMemrovaEndpoint(baseUrl),
       _clientFactory = clientFactory ?? HttpClient.new;

  final String baseUrl;
  final String token;
  final MemrovaHttpClientFactory _clientFactory;
  final Duration timeout;

  Future<Object?> _send(
    String method,
    String path, {
    Object? body,
    Map<String, String> query = const {},
    Map<String, String> extraHeaders = const {},
    bool requireV1 = true,
    bool includeAuth = true,
  }) async {
    if (requireV1 && !path.startsWith('/v1/')) {
      throw ArgumentError('Invalid Memrova API path: $path');
    }
    final baseUri = Uri.parse('$baseUrl$path');
    final uri = query.isEmpty
        ? baseUri
        : baseUri.replace(
            queryParameters: {
              for (final e in query.entries)
                if (e.value.isNotEmpty) e.key: e.value,
            },
          );
    final client = _clientFactory();
    client.connectionTimeout = timeout;
    try {
      final request = await client.openUrl(method, uri).timeout(timeout);
      request.followRedirects = false;
      request.headers.set('x-memrova-protocol', kMemrovaProtocolVersion);
      if (includeAuth && token.trim().isNotEmpty) {
        request.headers.set(HttpHeaders.authorizationHeader, 'Bearer ${token.trim()}');
      }
      for (final e in extraHeaders.entries) {
        request.headers.set(e.key, e.value);
      }
      if (body != null) {
        request.headers.contentType = ContentType.json;
        request.add(utf8.encode(jsonEncode(body)));
      }
      final response = await request.close().timeout(timeout);
      final rawBody = await response.transform(utf8.decoder).join().timeout(timeout);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        String code = 'http_error';
        String? message;
        String? requestId;
        bool retryable =
            response.statusCode == 429 || response.statusCode >= 500;
        if (rawBody.trim().isNotEmpty) {
          try {
            final parsed = jsonDecode(rawBody);
            if (parsed is Map<String, dynamic>) {
              code = parsed['code']?.toString() ?? code;
              message = parsed['message']?.toString();
              requestId = parsed['request_id']?.toString();
              if (parsed['retryable'] is bool) {
                retryable = parsed['retryable'] as bool;
              }
            }
          } catch (_) {
            message = rawBody.trim();
          }
        }
        throw MemrovaApiException(
          statusCode: response.statusCode,
          code: code,
          message: message,
          requestId: requestId,
          retryable: retryable,
        );
      }
      if (rawBody.trim().isEmpty) return const <String, dynamic>{};
      return jsonDecode(rawBody);
    } finally {
      client.close(force: true);
    }
  }

  Future<bool> health() async {
    final data = await _send(
      'GET',
      '/health',
      requireV1: false,
      includeAuth: false,
    );
    return data is Map<String, dynamic> && data['ok'] == true;
  }

  Future<MemrovaCapabilities> capabilities() async {
    final data = await _send('GET', '/v1/capabilities');
    if (data is! Map<String, dynamic>) {
      throw const MemrovaApiException(
        statusCode: 502,
        code: 'invalid_response',
        message: 'Unexpected capabilities response.',
      );
    }
    return MemrovaCapabilities.fromJson(data);
  }

  Future<MemrovaGrant> claimPairing({
    required String code,
    required String deviceName,
    String version = kMemrovaClientVersion,
  }) async {
    final data = await _send(
      'POST',
      '/v1/pairings/claim',
      includeAuth: false,
      body: {
        'code': code.trim(),
        'name': sanitizeMemrovaDeviceName(deviceName),
        'version': version,
      },
    );
    if (data is! Map<String, dynamic>) {
      throw const MemrovaApiException(
        statusCode: 502,
        code: 'invalid_response',
        message: 'Unexpected pairing response.',
      );
    }
    return MemrovaGrant.fromJson(data);
  }

  Future<List<String>> listProjects() async {
    final data = await _send('GET', '/v1/projects');
    if (data is! List<dynamic>) return const [];
    return [for (final item in data) item.toString()];
  }

  Future<String> createProject(String id) async {
    final data = await _send('POST', '/v1/projects', body: {'id': id});
    if (data is Map<String, dynamic> && data['id'] != null) {
      return data['id'].toString();
    }
    return id;
  }

  Future<String> bindProject({
    required String profile,
    required String projectId,
    required String rootHash,
    String? remote,
  }) async {
    final sanitizedRemote = sanitizeMemrovaGitRemote(remote);
    final body = <String, dynamic>{
      'profile': sanitizeMemrovaId(profile, fallback: 'default'),
      'project_id': projectId,
      'root_hash': rootHash,
      if (sanitizedRemote != null && sanitizedRemote.isNotEmpty)
        'remote': sanitizedRemote,
    };
    final data = await _send('POST', '/v1/bindings', body: body);
    if (data is Map<String, dynamic> && data['project_id'] != null) {
      return data['project_id'].toString();
    }
    return projectId;
  }

  Future<MemrovaContextPacket> getContext({
    required String stream,
    required String branch,
    String? worktree,
    String? taskId,
    String? query,
    String? head,
    int budget = 4000,
    String agent = 'antigravity',
  }) async {
    final body = <String, dynamic>{
      'stream': stream,
      'branch': branch,
      'budget': budget,
      'agent': agent,
      if (worktree != null && worktree.trim().isNotEmpty)
        'worktree': worktree.trim(),
      if (taskId != null && taskId.trim().isNotEmpty) 'task_id': taskId.trim(),
      if (query != null && query.trim().isNotEmpty) 'query': query.trim(),
      if (isValidGitHead(head)) 'head': head!.trim(),
    };
    final data = await _send('POST', '/v1/context', body: body);
    if (data is! Map<String, dynamic>) {
      throw const MemrovaApiException(
        statusCode: 502,
        code: 'invalid_response',
        message: 'Unexpected context response.',
      );
    }
    return MemrovaContextPacket.fromJson(data);
  }

  Future<List<MemrovaHandoffRecord>> listHandoffs({
    required String stream,
    String? branch,
    String? taskId,
  }) async {
    final data = await _send(
      'GET',
      '/v1/handoffs',
      query: {
        'stream': stream,
        if (branch != null && branch.trim().isNotEmpty) 'branch': branch.trim(),
        if (taskId != null && taskId.trim().isNotEmpty) 'task_id': taskId.trim(),
      },
    );
    if (data is List<dynamic>) {
      return data
          .whereType<Map<String, dynamic>>()
          .map(MemrovaHandoffRecord.fromJson)
          .toList();
    }
    if (data is Map<String, dynamic> && data['items'] is List<dynamic>) {
      return (data['items'] as List<dynamic>)
          .whereType<Map<String, dynamic>>()
          .map(MemrovaHandoffRecord.fromJson)
          .toList();
    }
    return const [];
  }

  Future<MemrovaPushReceipt> saveHandoff({
    required String stream,
    required String opId,
    required String entityId,
    int? baseRev,
    required Map<String, dynamic> payload,
  }) async {
    final data = await _send(
      'POST',
      '/v1/handoffs',
      body: {
        'stream': stream,
        'op_id': opId,
        'entity_id': entityId,
        'base_rev': baseRev,
        'payload': payload,
      },
    );
    if (data is! Map<String, dynamic>) {
      throw const MemrovaApiException(
        statusCode: 502,
        code: 'invalid_response',
        message: 'Unexpected handoff save response.',
      );
    }
    return MemrovaPushReceipt.fromJson(data);
  }

  Future<MemrovaPushReceipt> remember({
    required String stream,
    required String opId,
    required String entityId,
    required Map<String, dynamic> payload,
  }) async {
    final data = await _send(
      'POST',
      '/v1/memories',
      body: {
        'stream': stream,
        'op_id': opId,
        'entity_id': entityId,
        'base_rev': null,
        'payload': payload,
      },
    );
    if (data is! Map<String, dynamic>) {
      throw const MemrovaApiException(
        statusCode: 502,
        code: 'invalid_response',
        message: 'Unexpected memory create response.',
      );
    }
    return MemrovaPushReceipt.fromJson(data);
  }

  Future<MemrovaSearchResult> search({
    required String stream,
    String? query,
    String? branch,
    int limit = 20,
  }) async {
    final body = <String, dynamic>{
      'stream': stream,
      'limit': limit.clamp(1, 100),
      if (query != null && query.trim().isNotEmpty) 'query': query.trim(),
      if (branch != null && branch.trim().isNotEmpty) 'branch': branch.trim(),
    };
    final data = await _send('POST', '/v1/search', body: body);
    if (data is! Map<String, dynamic>) {
      throw const MemrovaApiException(
        statusCode: 502,
        code: 'invalid_response',
        message: 'Unexpected search response.',
      );
    }
    return MemrovaSearchResult.fromJson(data);
  }

  Future<MemrovaSyncPullPage> pull({
    required String stream,
    String? epoch,
    String? cursor,
  }) async {
    final data = await _send(
      'GET',
      '/v1/sync/pull',
      query: {
        'stream': stream,
        if (epoch != null && cursor != null) 'epoch': epoch,
        if (epoch != null && cursor != null) 'cursor': cursor,
      },
    );
    if (data is! Map<String, dynamic>) {
      throw const MemrovaApiException(
        statusCode: 502,
        code: 'invalid_response',
        message: 'Unexpected sync pull response.',
      );
    }
    return MemrovaSyncPullPage.fromJson(data);
  }

  Future<List<MemrovaPushReceipt>> push({
    required String stream,
    required String epoch,
    required String barrier,
    required List<Map<String, dynamic>> operations,
  }) async {
    final data = await _send(
      'POST',
      '/v1/sync/push',
      body: {
        'stream': stream,
        'epoch': epoch,
        'barrier': barrier,
        'operations': operations,
      },
    );
    if (data is! Map<String, dynamic>) {
      throw const MemrovaApiException(
        statusCode: 502,
        code: 'invalid_response',
        message: 'Unexpected sync push response.',
      );
    }
    return (data['results'] as List<dynamic>? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(MemrovaPushReceipt.fromJson)
        .toList();
  }
}
