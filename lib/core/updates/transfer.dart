import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../diag_reporter.dart';

import 'integrity.dart';

const int _kMaxMetadataBytes = 4 * 1024 * 1024;

const int _kMaxAssetBytes = 512 * 1024 * 1024;

const Duration _kMetadataTimeout = Duration(seconds: 15);

const Duration _kDownloadIdleTimeout = Duration(seconds: 30);

const Duration _kDownloadDeadline = Duration(minutes: 20);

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

  Future<String> getText(String url, {int? generation}) async {
    for (var attempt = 0; ; attempt++) {
      try {
        return await _httpGetText(url, generation: generation);
      } catch (e) {
        if (generation != null && _isCancelled(generation)) {
          throw const AppUpdateCancelledException();
        }
        final retryable =
            e is SocketException ||
            (e is HttpException &&
                !e.message.startsWith('HTTP ') &&
                !e.message.contains('exceeds'));
        if (attempt > 0 || !retryable) rethrow;
      }
    }
  }

  Future<String> _httpGetText(String url, {int? generation}) async {
    final uri = Uri.parse(url);
    final client = _httpClientFactory()..connectionTimeout = _kMetadataTimeout;
    if (generation != null) _activeDownloadClient = client;
    final elapsed = Stopwatch()..start();
    try {
      final request = await client.getUrl(uri).timeout(_kMetadataTimeout);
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
      final response = await request.close().timeout(
        _remaining(_kMetadataTimeout, elapsed),
      );
      if (response.statusCode == 403 || response.statusCode == 429) {
        throw HttpException(
          'GitHub API rate limit reached (HTTP ${response.statusCode}). Try again in a few minutes.',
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
      return utf8.decode(bytes.takeBytes());
    } finally {
      if (generation != null && identical(_activeDownloadClient, client)) {
        _activeDownloadClient = null;
      }
      client.close(force: true);
    }
  }

  Future<void> download(
    String url,
    File target, {
    required int expectedSize,
    required int generation,
    required void Function(int received, int total) onProgress,
  }) async {
    final uri = Uri.parse(url);
    final client = _httpClientFactory()
      ..autoUncompress = false
      ..connectionTimeout = _kDownloadIdleTimeout;
    _activeDownloadClient = client;
    final elapsed = Stopwatch()..start();
    RandomAccessFile? sink;
    try {
      final request = await client.getUrl(uri).timeout(_kDownloadIdleTimeout);
      request.headers.set(
        HttpHeaders.userAgentHeader,
        'Repultion/${_currentVersion()}',
      );
      final response = await request.close().timeout(_kDownloadIdleTimeout);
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
