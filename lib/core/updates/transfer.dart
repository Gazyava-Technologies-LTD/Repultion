import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../diag_reporter.dart';

import 'integrity.dart';
import 'releases.dart';
import 'zip_piece_download.dart';

const int _kMaxRedirects = 5;

const int _kMaxMetadataBytes = 4 * 1024 * 1024;

const int _kMaxAssetBytes = 512 * 1024 * 1024;

const Duration _kMetadataTimeout = Duration(seconds: 15);

const Duration _kDownloadIdleTimeout = Duration(seconds: 30);

const Duration _kDownloadDeadline = Duration(minutes: 20);

/// Creates an [HttpClient] configured to honour proxy environment variables.
HttpClient createUpdateHttpClient({Map<String, String>? environment}) =>
    HttpClient()
      ..findProxy = environment == null
          ? HttpClient.findProxyFromEnvironment
          : (uri) => HttpClient.findProxyFromEnvironment(
              uri,
              environment: environment,
            );

String _formatUtcTimestamp(DateTime utc) {
  final t = utc.toUtc();
  String two(int v) => v.toString().padLeft(2, '0');
  return '${t.year.toString().padLeft(4, '0')}-${two(t.month)}-${two(t.day)} '
      '${two(t.hour)}:${two(t.minute)}:${two(t.second)} UTC';
}

String? _formatResetHint(HttpHeaders headers, DateTime nowUtc) {
  final retryAfterRaw = headers.value(HttpHeaders.retryAfterHeader)?.trim();
  if (retryAfterRaw != null && retryAfterRaw.isNotEmpty) {
    final delaySeconds = int.tryParse(retryAfterRaw);
    if (delaySeconds != null && delaySeconds >= 0) {
      final resetAt = nowUtc.add(Duration(seconds: delaySeconds));
      return 'Retry after ${delaySeconds}s (at ${_formatUtcTimestamp(resetAt)}).';
    }
    try {
      final parsed = HttpDate.parse(retryAfterRaw).toUtc();
      return 'Retry after ${_formatUtcTimestamp(parsed)}.';
    } on HttpException catch (e, st) {
      reportCaughtError('APP_UPDATER_RETRY_AFTER', e, st, 'DEBUG');
    }
  }

  final resetRaw = headers.value('x-ratelimit-reset')?.trim();
  if (resetRaw != null && resetRaw.isNotEmpty) {
    final epochSeconds = int.tryParse(resetRaw);
    if (epochSeconds != null &&
        epochSeconds > 0 &&
        epochSeconds <= 8640000000000) {
      final resetAt = DateTime.fromMillisecondsSinceEpoch(
        epochSeconds * 1000,
        isUtc: true,
      );
      return 'Retry after ${_formatUtcTimestamp(resetAt)}.';
    }
  }
  return null;
}

String _formatStatusError(
  HttpClientResponse response,
  Uri uri,
  DateTime nowUtc,
) {
  final code = response.statusCode;
  final remaining = response.headers.value('x-ratelimit-remaining')?.trim();
  final resetHint = _formatResetHint(response.headers, nowUtc);
  final isRateLimit = code == 429 || remaining == '0';
  if (isRateLimit) {
    final label = uri.host == 'api.github.com'
        ? 'GitHub API rate limit reached'
        : 'Rate limit reached';
    return resetHint != null
        ? 'HTTP $code: $label. $resetHint'
        : 'HTTP $code: $label. Try again in a few minutes.';
  }
  return resetHint != null ? 'HTTP $code. $resetHint' : 'HTTP $code';
}

/// Metadata checks may run independently. Only the download and its
/// checksum request belong to the cancellable transfer.
class AppUpdateTransfer {
  AppUpdateTransfer({
    required this._httpClientFactory,
    required this._currentVersion,
    required this._isCancelled,
  });

  final HttpClient Function() _httpClientFactory;
  final String Function() _currentVersion;
  final bool Function(int) _isCancelled;
  HttpClient? _activeDownloadClient;

  void cancel({bool disposing = false}) {
    final client = _activeDownloadClient;
    _activeDownloadClient = null;
    if (client != null) {
      try {
        client.close(force: true);
      } catch (e, st) {
        reportCaughtError(
          disposing ? 'APP_UPDATER_DISPOSE' : 'APP_UPDATER_CANCEL',
          e,
          st,
          'DEBUG',
        );
      }
    }
  }

  Future<Uint8List> getBytes(String url, {int? generation}) async {
    for (var attempt = 0; ; attempt++) {
      try {
        return await _httpGetBytes(url, generation: generation);
      } catch (e) {
        if (generation != null && _isCancelled(generation)) {
          throw const AppUpdateCancelledException();
        }
        final retryable =
            e is SocketException ||
            (e is HttpException &&
                !e.message.startsWith('HTTP ') &&
                !e.message.startsWith('Blocked ') &&
                !e.message.contains('exceeds') &&
                !e.message.toLowerCase().contains('redirect'));
        if (attempt > 0 || !retryable) rethrow;
      }
    }
  }

  Future<String> getText(String url, {int? generation}) async =>
      utf8.decode(await getBytes(url, generation: generation));

  static bool _isRedirectStatus(int statusCode) =>
      statusCode == HttpStatus.movedPermanently ||
      statusCode == HttpStatus.found ||
      statusCode == HttpStatus.seeOther ||
      statusCode == HttpStatus.temporaryRedirect ||
      statusCode == HttpStatus.permanentRedirect;

  static Duration _minTimeout(Duration a, Duration b) => a < b ? a : b;

  Future<({HttpClientResponse response, Uri uri})> _openGet(
    HttpClient client,
    Uri initialUri, {
    required Stopwatch elapsed,
    required Duration deadline,
    required Duration requestTimeout,
    int? generation,
    required void Function(HttpClientRequest request, Uri uri) configureHeaders,
  }) async {
    final requireHttps = initialUri.scheme.toLowerCase() == 'https';
    if (requireHttps && !isSafeHttpsUpdateUrl(initialUri.toString())) {
      throw HttpException(
        'Blocked unsafe HTTPS update URL.',
        uri: initialUri,
      );
    }
    var currentUri = initialUri;
    for (var hop = 0; ; hop++) {
      if (generation != null && _isCancelled(generation)) {
        throw const AppUpdateCancelledException();
      }
      final request = await client
          .getUrl(currentUri)
          .timeout(_minTimeout(_remaining(deadline, elapsed), requestTimeout));
      request.followRedirects = false;
      configureHeaders(request, currentUri);
      final response = await request.close().timeout(
        _minTimeout(_remaining(deadline, elapsed), requestTimeout),
      );
      if (!_isRedirectStatus(response.statusCode)) {
        return (response: response, uri: currentUri);
      }
      final String? location;
      try {
        location = response.headers.value(HttpHeaders.locationHeader)?.trim();
      } on HttpException catch (e) {
        await response.listen((_) {}).cancel();
        throw HttpException(
          'Invalid redirect Location header: ${e.message}',
          uri: currentUri,
        );
      }
      if (location == null || location.isEmpty) {
        return (response: response, uri: currentUri);
      }
      final sub = response.listen((_) {});
      await sub.cancel();
      if (hop >= _kMaxRedirects) {
        throw HttpException(
          'Too many redirects (max $_kMaxRedirects).',
          uri: currentUri,
        );
      }
      final nextUri = currentUri.resolve(location);
      if (requireHttps && !isSafeHttpsUpdateUrl(nextUri.toString())) {
        final msg = nextUri.scheme.toLowerCase() == 'https'
            ? 'Blocked unsafe update redirect URL.'
            : 'Blocked unsafe update redirect from HTTPS to ${nextUri.scheme}.';
        throw HttpException(msg, uri: nextUri);
      }
      final scheme = nextUri.scheme.toLowerCase();
      if (!requireHttps && scheme != 'http' && scheme != 'https') {
        throw HttpException(
          'Unsupported update redirect scheme: ${nextUri.scheme}.',
          uri: nextUri,
        );
      }
      currentUri = nextUri;
    }
  }

  Future<Uint8List> _httpGetBytes(String url, {int? generation}) async {
    final initialUri = Uri.parse(url);
    final client = _httpClientFactory()..connectionTimeout = _kMetadataTimeout;
    if (generation != null) _activeDownloadClient = client;
    final elapsed = Stopwatch()..start();
    try {
      final result = await _openGet(
        client,
        initialUri,
        elapsed: elapsed,
        deadline: _kMetadataTimeout,
        requestTimeout: _kMetadataTimeout,
        generation: generation,
        configureHeaders: (request, uri) {
          request.headers.set(
            HttpHeaders.userAgentHeader,
            'Repultion/${_currentVersion()}',
          );
          if (uri.host == 'api.github.com') {
            request.headers.set(
              HttpHeaders.acceptHeader,
              'application/vnd.github+json',
            );
          }
        },
      );
      final response = result.response;
      final uri = result.uri;
      if (response.statusCode == 403 || response.statusCode == 429) {
        throw HttpException(
          _formatStatusError(response, uri, DateTime.now().toUtc()),
          uri: uri,
        );
      }
      if (response.statusCode != HttpStatus.ok) {
        throw HttpException('HTTP ${response.statusCode}', uri: uri);
      }
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in _streamBounded(
        response,
        uri: uri,
        maxBytes: _kMaxMetadataBytes,
        elapsed: elapsed,
        deadline: _kMetadataTimeout,
        idleTimeout: _kMetadataTimeout,
        generation: generation,
      )) {
        bytes.add(chunk);
      }
      return bytes.takeBytes();
    } finally {
      if (generation != null && identical(_activeDownloadClient, client)) {
        _activeDownloadClient = null;
      }
      client.close(force: true);
    }
  }

  /// Attempts to assemble a ZIP archive incrementally from [baseZip] using HTTP
  /// byte-range requests. Returns `null` when Range requests or entry reuse
  /// are unavailable so the caller can fall back to [download].
  Future<({int downloaded, int total})?> downloadDeltaZip(
    String url, {
    required File baseZip,
    required File target,
    required int generation,
    required void Function(int received, int total) onProgress,
    bool centralDirectoryFollowsData = true,
  }) {
    HttpClient? ownedClient;
    return ZipPieceDownload.assemble(
      httpClientFactory: _httpClientFactory,
      url: url,
      userAgent: 'Repultion/${_currentVersion()}',
      base: baseZip,
      target: target,
      centralDirectoryFollowsData: centralDirectoryFollowsData,
      onProgress: onProgress,
      isCancelled: () => _isCancelled(generation),
      onActiveClient: (client) {
        if (client != null) {
          ownedClient = client;
          _activeDownloadClient = client;
        } else if (ownedClient != null &&
            identical(_activeDownloadClient, ownedClient)) {
          _activeDownloadClient = null;
          ownedClient = null;
        }
      },
    );
  }

  Future<void> download(
    String url,
    File target, {
    required int expectedSize,
    required int generation,
    required void Function(int received, int total) onProgress,
  }) async {
    final initialUri = Uri.parse(url);
    final client = _httpClientFactory()
      ..autoUncompress = false
      ..connectionTimeout = _kDownloadIdleTimeout;
    _activeDownloadClient = client;
    final elapsed = Stopwatch()..start();
    RandomAccessFile? sink;
    try {
      final result = await _openGet(
        client,
        initialUri,
        elapsed: elapsed,
        deadline: _kDownloadDeadline,
        requestTimeout: _kDownloadIdleTimeout,
        generation: generation,
        configureHeaders: (request, _) {
          request.headers.set(
            HttpHeaders.userAgentHeader,
            'Repultion/${_currentVersion()}',
          );
        },
      );
      final response = result.response;
      final uri = result.uri;
      if (response.statusCode != HttpStatus.ok) {
        throw HttpException(
          'Download failed (HTTP ${response.statusCode}).',
          uri: uri,
        );
      }

      final total = response.contentLength > 0
          ? response.contentLength
          : expectedSize;
      var received = 0;
      var lastEmitMs = 0;

      sink = await target.open(mode: FileMode.write);
      await for (final chunk in _streamBounded(
        response,
        uri: uri,
        maxBytes: _kMaxAssetBytes,
        elapsed: elapsed,
        deadline: _kDownloadDeadline,
        idleTimeout: _kDownloadIdleTimeout,
        generation: generation,
      )) {
        await sink.writeFrom(chunk);
        received += chunk.length;
        final nowMs = elapsed.elapsedMilliseconds;
        if (nowMs - lastEmitMs >= 50 || (total > 0 && received >= total)) {
          lastEmitMs = nowMs;
          onProgress(received, total);
        }
      }
      await sink.flush();
      await sink.close();
      sink = null;

      if (received == 0 ||
          (response.contentLength > 0 && received != response.contentLength)) {
        throw const FormatException('Downloaded update file is incomplete.');
      }
    } finally {
      if (sink != null) {
        try {
          await sink.close();
        } catch (e, st) {
          reportCaughtError('APP_UPDATER_CLOSE', e, st, 'DEBUG');
        }
      }
      if (identical(_activeDownloadClient, client)) {
        _activeDownloadClient = null;
      }
      client.close(force: true);
    }
  }

  Stream<List<int>> _streamBounded(
    HttpClientResponse response, {
    required Uri uri,
    required int maxBytes,
    required Stopwatch elapsed,
    required Duration deadline,
    required Duration idleTimeout,
    int? generation,
  }) async* {
    if (response.contentLength > maxBytes) {
      throw HttpException('Download exceeds $maxBytes bytes', uri: uri);
    }
    final iter = StreamIterator<List<int>>(response);
    var total = 0;
    try {
      while (true) {
        if (generation != null && _isCancelled(generation)) {
          throw const AppUpdateCancelledException();
        }
        final rem = _remaining(deadline, elapsed);
        final stepTimeout = rem < idleTimeout ? rem : idleTimeout;
        if (!await iter.moveNext().timeout(stepTimeout)) {
          return;
        }
        if (generation != null && _isCancelled(generation)) {
          throw const AppUpdateCancelledException();
        }
        final chunk = iter.current;
        total += chunk.length;
        if (total > maxBytes) {
          throw HttpException('Download exceeds $maxBytes bytes', uri: uri);
        }
        yield chunk;
      }
    } finally {
      await iter.cancel();
    }
  }

  static Duration _remaining(Duration deadline, Stopwatch elapsed) {
    final rem = deadline - elapsed.elapsed;
    if (rem <= Duration.zero) {
      throw TimeoutException('Update request timed out.', deadline);
    }
    return rem;
  }
}
