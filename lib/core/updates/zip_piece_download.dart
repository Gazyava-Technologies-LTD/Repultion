import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import '../diag_reporter.dart';
import 'integrity.dart';
import 'releases.dart';
import 'zip_layout.dart';

const int _kMaxRangeRedirects = 5;
const int _kMaxAssetBytes = 512 * 1024 * 1024;
const Duration _kRangeIdleTimeout = Duration(seconds: 30);
const Duration _kRangeDeadline = Duration(minutes: 20);

/// Assembles an updated ZIP archive by reusing unchanged entries from a local
/// cached ZIP ([base]) and downloading only the changed byte ranges via HTTP
/// `Range` requests.
class ZipPieceDownload {
  ZipPieceDownload._();

  /// Small entries are cheaper to fetch alongside adjacent headers than to
  /// split into separate Range requests.
  static const int minReuse = 64 * 1024;

  /// Fall back to a full download when fewer than 25% of bytes can be reused.
  static const double minShare = 0.25;

  static Future<({int downloaded, int total})?> assemble({
    required HttpClient Function() httpClientFactory,
    required String url,
    required String userAgent,
    required File base,
    required File target,
    bool centralDirectoryFollowsData = false,
    void Function(int received, int total)? onProgress,
    bool Function()? isCancelled,
    void Function(HttpClient? client)? onActiveClient,
  }) async {
    final initialUri = Uri.parse(url);
    final requireHttps = initialUri.scheme.toLowerCase() == 'https';
    if (requireHttps && !isSafeHttpsUpdateUrl(url)) {
      throw HttpException('Blocked unsafe HTTPS update URL.', uri: initialUri);
    }

    final client = httpClientFactory()
      ..autoUncompress = false
      ..connectionTimeout = _kRangeIdleTimeout;
    onActiveClient?.call(client);
    final elapsed = Stopwatch()..start();

    try {
      final probe = await _probe(
        client,
        initialUri,
        requireHttps: requireHttps,
        userAgent: userAgent,
        elapsed: elapsed,
        isCancelled: isCancelled,
      );
      if (probe == null) return null;
      final (:uri, :total) = probe;
      if (total <= 22 || total > _kMaxAssetBytes) return null;

      final tailStart = math.max(0, total - 128 * 1024);
      final tail = await _fetch(
        client,
        uri,
        tailStart,
        total,
        userAgent: userAgent,
        elapsed: elapsed,
        isCancelled: isCancelled,
      );
      final end = ZipLayout.findEnd(tail);
      if (end == null) return null;
      final cdStart = end.centralDirectoryOffset;
      final cdEnd = cdStart + end.centralDirectorySize;
      if (cdEnd > total || cdStart < 0 || end.centralDirectorySize <= 0) {
        return null;
      }
      final cd = cdStart >= tailStart
          ? Uint8List.sublistView(tail, cdStart - tailStart, cdEnd - tailStart)
          : await _fetch(
              client,
              uri,
              cdStart,
              cdEnd,
              userAgent: userAgent,
              elapsed: elapsed,
              isCancelled: isCancelled,
            );
      final entries = ZipLayout.parseCentralDirectory(cd, end.entryCount)
        ..sort((a, b) => a.localHeaderOffset.compareTo(b.localHeaderOffset));
      if (entries.isEmpty || entries.last.localHeaderOffset >= cdStart) {
        return null;
      }

      final source = await base.open();
      try {
        final plan = _plan(
          entries,
          await _reusable(source),
          total,
          lastDataEnd: centralDirectoryFollowsData ? cdStart : null,
        );
        if (plan == null) return null;
        final toDownload = plan.pieces
            .where((p) => p.download)
            .fold<int>(0, (sum, p) => sum + p.length);

        final out = await target.open(mode: FileMode.write);
        var received = 0;
        var lastEmitMs = 0;
        var ok = false;
        try {
          for (final piece in plan.pieces) {
            if (isCancelled?.call() ?? false) {
              throw const AppUpdateCancelledException();
            }
            if (piece.download) {
              await _stream(
                client,
                uri,
                piece.at,
                piece.at + piece.length,
                out,
                userAgent: userAgent,
                elapsed: elapsed,
                isCancelled: isCancelled,
                onChunk: (n) {
                  received += n;
                  final nowMs = elapsed.elapsedMilliseconds;
                  if (nowMs - lastEmitMs >= 50 ||
                      (toDownload > 0 && received >= toDownload)) {
                    lastEmitMs = nowMs;
                    onProgress?.call(received, toDownload);
                  }
                },
              );
            } else {
              await _copy(
                source,
                piece.from,
                piece.length,
                out,
                isCancelled: isCancelled,
              );
            }
          }
          await out.flush();
          if (await out.length() != total) {
            throw StateError('Assembled update archive has unexpected length.');
          }
          // Verify that local header offsets inferred from the central directory
          // match the actual local file headers written to disk.
          for (final (header, data) in plan.reusedAt) {
            await out.setPosition(header);
            final headerLen = ZipLayout.localHeaderLength(
              await out.read(ZipLayout.localHeaderSize),
            );
            if (headerLen == null || header + headerLen != data) {
              throw StateError('Local ZIP header at $header does not match.');
            }
          }
          ok = true;
        } finally {
          await out.close();
          if (!ok && await target.exists()) {
            try {
              await target.delete();
            } catch (e, st) {
              reportCaughtError('APP_UPDATER_DELTA_CLEANUP', e, st, 'DEBUG');
            }
          }
        }
        return (downloaded: toDownload, total: total);
      } finally {
        await source.close();
      }
    } finally {
      onActiveClient?.call(null);
      client.close(force: true);
    }
  }

  static Future<Map<String, int>> _reusable(RandomAccessFile source) async {
    final length = await source.length();
    if (length < 22) return const {};
    final tailStart = math.max(0, length - 128 * 1024);
    await source.setPosition(tailStart);
    final tail = await source.read(length - tailStart);
    final end = ZipLayout.findEnd(tail);
    if (end == null) return const {};
    if (end.centralDirectoryOffset + end.centralDirectorySize > length) {
      return const {};
    }
    await source.setPosition(end.centralDirectoryOffset);
    final cd = await source.read(end.centralDirectorySize);
    final found = <String, int>{};
    for (final e in ZipLayout.parseCentralDirectory(cd, end.entryCount)) {
      if (e.compressedSize < minReuse || e.isEncrypted) continue;
      if (e.localHeaderOffset + ZipLayout.localHeaderSize > length) continue;
      await source.setPosition(e.localHeaderOffset);
      final header = ZipLayout.localHeaderLength(
        await source.read(ZipLayout.localHeaderSize),
      );
      if (header == null) continue;
      if (e.localHeaderOffset + header + e.compressedSize > length) continue;
      found[e.contentKey] = e.localHeaderOffset + header;
    }
    return found;
  }

  static _Plan? _plan(
    List<ZipEntry> entries,
    Map<String, int> reusable,
    int total, {
    required int? lastDataEnd,
  }) {
    final pieces = <_Piece>[];
    final reusedAt = <(int, int)>[];
    var cursor = 0;
    var reused = 0;
    for (var i = 0; i < entries.length; i++) {
      final end = i + 1 < entries.length
          ? entries[i + 1].localHeaderOffset
          : lastDataEnd;
      if (end == null) break;
      final e = entries[i];
      final from = reusable[e.contentKey];
      if (from == null ||
          e.compressedSize < minReuse ||
          e.isEncrypted ||
          e.hasDataDescriptor) {
        continue;
      }
      final data = end - e.compressedSize;
      if (data <
              e.localHeaderOffset +
                  ZipLayout.localHeaderSize +
                  e.nameBytes.length ||
          data < cursor) {
        continue;
      }
      if (data > cursor) pieces.add(_Piece.download(cursor, data - cursor));
      pieces.add(_Piece.copy(from, e.compressedSize));
      reusedAt.add((e.localHeaderOffset, data));
      cursor = data + e.compressedSize;
      reused += e.compressedSize;
    }
    if (reused < total * minShare) return null;
    if (cursor < total) {
      pieces.add(_Piece.download(cursor, total - cursor));
    }
    return _Plan(pieces, reusedAt);
  }

  static bool _isRedirectStatus(int statusCode) =>
      statusCode == HttpStatus.movedPermanently ||
      statusCode == HttpStatus.found ||
      statusCode == HttpStatus.seeOther ||
      statusCode == HttpStatus.temporaryRedirect ||
      statusCode == HttpStatus.permanentRedirect;

  static Duration _stepTimeout(Stopwatch elapsed) {
    final rem = _kRangeDeadline - elapsed.elapsed;
    if (rem <= Duration.zero) {
      throw TimeoutException('Delta update timed out.', _kRangeDeadline);
    }
    return rem < _kRangeIdleTimeout ? rem : _kRangeIdleTimeout;
  }

  static Future<({Uri uri, int total})?> _probe(
    HttpClient client,
    Uri initialUri, {
    required bool requireHttps,
    required String userAgent,
    required Stopwatch elapsed,
    required bool Function()? isCancelled,
  }) async {
    var uri = initialUri;
    // Resolve redirects once (e.g. GitHub Release -> signed CDN URL) so every
    // subsequent Range request hits the final object storage URL directly.
    for (var hop = 0; hop <= _kMaxRangeRedirects; hop++) {
      if (isCancelled?.call() ?? false) {
        throw const AppUpdateCancelledException();
      }
      final req = await client.getUrl(uri).timeout(_stepTimeout(elapsed));
      req.followRedirects = false;
      req.headers.set(HttpHeaders.userAgentHeader, userAgent);
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-0');
      final response = await req.close().timeout(_stepTimeout(elapsed));

      if (response.statusCode == HttpStatus.partialContent) {
        final range = _contentRange(
          response.headers.value(HttpHeaders.contentRangeHeader),
        );
        if (range == null ||
            range.start != 0 ||
            range.end != 0 ||
            range.total <= 0) {
          await response.listen((_) {}).cancel();
          return null;
        }
        var got = 0;
        final iter = StreamIterator<List<int>>(response);
        try {
          while (true) {
            if (isCancelled?.call() ?? false) {
              throw const AppUpdateCancelledException();
            }
            if (!await iter.moveNext().timeout(_stepTimeout(elapsed))) {
              break;
            }
            if (isCancelled?.call() ?? false) {
              throw const AppUpdateCancelledException();
            }
            got += iter.current.length;
            if (got > 1) return null;
          }
        } on TimeoutException {
          return null;
        } finally {
          await iter.cancel();
        }
        if (got != 1) return null;
        return (uri: uri, total: range.total);
      }

      if (_isRedirectStatus(response.statusCode)) {
        final location = response.headers
            .value(HttpHeaders.locationHeader)
            ?.trim();
        await response.listen((_) {}).cancel();
        if (location == null || location.isEmpty) return null;
        if (hop >= _kMaxRangeRedirects) return null;
        final nextUri = uri.resolve(location);
        if (requireHttps && !isSafeHttpsUpdateUrl(nextUri.toString())) {
          throw HttpException(
            'Blocked unsafe update redirect URL.',
            uri: nextUri,
          );
        }
        final scheme = nextUri.scheme.toLowerCase();
        if (!requireHttps && scheme != 'http' && scheme != 'https') {
          return null;
        }
        uri = nextUri;
        continue;
      }

      // Server returned 200 or another non-206 status: abort and let the caller
      // perform a regular single-request download.
      await response.listen((_) {}).cancel();
      return null;
    }
    return null;
  }

  static Future<Uint8List> _fetch(
    HttpClient client,
    Uri uri,
    int start,
    int end, {
    required String userAgent,
    required Stopwatch elapsed,
    required bool Function()? isCancelled,
  }) async {
    final bytes = BytesBuilder(copy: false);
    await _request(
      client,
      uri,
      start,
      end,
      userAgent: userAgent,
      elapsed: elapsed,
      isCancelled: isCancelled,
      sink: (chunk) async => bytes.add(chunk),
    );
    return bytes.takeBytes();
  }

  static Future<void> _stream(
    HttpClient client,
    Uri uri,
    int start,
    int end,
    RandomAccessFile out, {
    required String userAgent,
    required Stopwatch elapsed,
    required bool Function()? isCancelled,
    required void Function(int) onChunk,
  }) => _request(
    client,
    uri,
    start,
    end,
    userAgent: userAgent,
    elapsed: elapsed,
    isCancelled: isCancelled,
    sink: (chunk) async {
      await out.writeFrom(chunk);
      onChunk(chunk.length);
    },
  );

  static Future<void> _request(
    HttpClient client,
    Uri uri,
    int start,
    int end, {
    required String userAgent,
    required Stopwatch elapsed,
    required bool Function()? isCancelled,
    required Future<void> Function(List<int> chunk) sink,
  }) async {
    if (end <= start) return;
    if (isCancelled?.call() ?? false) {
      throw const AppUpdateCancelledException();
    }
    final req = await client.getUrl(uri).timeout(_stepTimeout(elapsed));
    req.followRedirects = false;
    req.headers.set(HttpHeaders.userAgentHeader, userAgent);
    req.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-${end - 1}');
    final response = await req.close().timeout(_stepTimeout(elapsed));
    final range = _contentRange(
      response.headers.value(HttpHeaders.contentRangeHeader),
    );
    if (response.statusCode != HttpStatus.partialContent ||
        range == null ||
        range.start != start ||
        range.end != end - 1) {
      await response.listen((_) {}).cancel();
      throw StateError('Server ignored byte range $start-${end - 1}.');
    }

    final expectedLen = end - start;
    var got = 0;
    final iter = StreamIterator<List<int>>(response);
    try {
      while (true) {
        if (isCancelled?.call() ?? false) {
          throw const AppUpdateCancelledException();
        }
        if (!await iter.moveNext().timeout(_stepTimeout(elapsed))) {
          break;
        }
        if (isCancelled?.call() ?? false) {
          throw const AppUpdateCancelledException();
        }
        final chunk = iter.current;
        got += chunk.length;
        if (got > expectedLen) {
          throw StateError('Byte range $start-${end - 1} overran.');
        }
        await sink(chunk);
      }
    } finally {
      await iter.cancel();
    }
    if (got != expectedLen) {
      throw StateError(
        'Byte range $start-${end - 1} ended early after $got/$expectedLen bytes.',
      );
    }
  }

  static Future<void> _copy(
    RandomAccessFile source,
    int from,
    int length,
    RandomAccessFile out, {
    required bool Function()? isCancelled,
  }) async {
    await source.setPosition(from);
    var left = length;
    while (left > 0) {
      if (isCancelled?.call() ?? false) {
        throw const AppUpdateCancelledException();
      }
      final chunk = await source.read(math.min(left, 1 << 20));
      if (chunk.isEmpty) throw StateError('Local cached ZIP ended early.');
      await out.writeFrom(chunk);
      left -= chunk.length;
    }
  }

  static ({int start, int end, int total})? _contentRange(String? header) {
    final m = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$').firstMatch(header ?? '');
    if (m == null) return null;
    return (
      start: int.parse(m[1]!),
      end: int.parse(m[2]!),
      total: int.parse(m[3]!),
    );
  }
}

class _Plan {
  _Plan(this.pieces, this.reusedAt);

  final List<_Piece> pieces;
  final List<(int, int)> reusedAt;
}

class _Piece {
  _Piece.download(this.at, this.length) : download = true, from = 0;
  _Piece.copy(this.from, this.length) : download = false, at = 0;

  final bool download;
  final int at;
  final int from;
  final int length;
}
