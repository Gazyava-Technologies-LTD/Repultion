import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

final Uint32List _sha256Init = _computeSha256InitialHash();

final Uint32List _sha256RoundK = _computeSha256RoundConstants();

List<int> _firstPrimes(int count) {
  final primes = <int>[];
  var candidate = 2;
  while (primes.length < count) {
    var prime = true;
    for (final existing in primes) {
      if (existing * existing > candidate) break;
      if (candidate % existing == 0) {
        prime = false;
        break;
      }
    }
    if (prime) primes.add(candidate);
    candidate++;
  }
  return primes;
}

int _fractionalBits32(double value) {
  final frac = value - value.floorToDouble();
  return (frac * 4294967296.0).floor() & 0xffffffff;
}

Uint32List _computeSha256InitialHash() {
  final primes = _firstPrimes(8);
  final out = Uint32List(8);
  for (var i = 0; i < 8; i++) {
    out[i] = _fractionalBits32(math.sqrt(primes[i]));
  }
  return out;
}

Uint32List _computeSha256RoundConstants() {
  final primes = _firstPrimes(64);
  final out = Uint32List(64);
  for (var i = 0; i < 64; i++) {
    out[i] = _fractionalBits32(math.pow(primes[i], 1.0 / 3.0).toDouble());
  }
  return out;
}

/// Incremental streaming SHA-256 implementation conforming to FIPS 180-4.
class Sha256Sink {
  Sha256Sink() {
    _h.setAll(0, _sha256Init);
  }

  final Uint32List _h = Uint32List(8);
  final Uint32List _schedule = Uint32List(64);
  final Uint8List _block = Uint8List(64);
  int _blockPos = 0;
  int _totalBytes = 0;
  bool _closed = false;
  String? _hexDigest;

  /// Appends [chunk] bytes into the running hash.
  void add(List<int> chunk) {
    if (_closed) {
      throw StateError('Cannot add bytes after Sha256Sink has been closed.');
    }
    var offset = 0;
    final len = chunk.length;
    _totalBytes += len;
    while (offset < len) {
      final take = math.min(64 - _blockPos, len - offset);
      for (var i = 0; i < take; i++) {
        _block[_blockPos + i] = chunk[offset + i] & 0xff;
      }
      _blockPos += take;
      offset += take;
      if (_blockPos == 64) {
        _compress(_block);
        _blockPos = 0;
      }
    }
  }

  /// Finalizes padding and returns the lowercase 64-character hex digest.
  String close() {
    if (_closed) return _hexDigest!;
    _closed = true;

    _block[_blockPos++] = 0x80;
    if (_blockPos > 56) {
      _block.fillRange(_blockPos, 64, 0);
      _compress(_block);
      _blockPos = 0;
    }
    _block.fillRange(_blockPos, 56, 0);

    final highBits = (_totalBytes >>> 29) & 0xffffffff;
    final lowBits = (_totalBytes << 3) & 0xffffffff;
    final tail = ByteData.sublistView(_block, 56, 64);
    tail.setUint32(0, highBits, Endian.big);
    tail.setUint32(4, lowBits, Endian.big);
    _compress(_block);

    final sb = StringBuffer();
    for (var i = 0; i < 8; i++) {
      sb.write(_h[i].toRadixString(16).padLeft(8, '0'));
    }
    _hexDigest = sb.toString();
    return _hexDigest!;
  }

  static int _rotr(int x, int n) => ((x >>> n) | (x << (32 - n))) & 0xffffffff;

  void _compress(Uint8List block) {
    final view = ByteData.sublistView(block);
    final w = _schedule;
    for (var i = 0; i < 16; i++) {
      w[i] = view.getUint32(i * 4, Endian.big);
    }
    for (var i = 16; i < 64; i++) {
      final s0 = _rotr(w[i - 15], 7) ^ _rotr(w[i - 15], 18) ^ (w[i - 15] >>> 3);
      final s1 = _rotr(w[i - 2], 17) ^ _rotr(w[i - 2], 19) ^ (w[i - 2] >>> 10);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xffffffff;
    }

    var a = _h[0];
    var b = _h[1];
    var c = _h[2];
    var d = _h[3];
    var e = _h[4];
    var f = _h[5];
    var g = _h[6];
    var h = _h[7];

    for (var i = 0; i < 64; i++) {
      final sum1 = _rotr(e, 6) ^ _rotr(e, 11) ^ _rotr(e, 25);
      final ch = (e & f) ^ ((~e & 0xffffffff) & g);
      final t1 = (h + sum1 + ch + _sha256RoundK[i] + w[i]) & 0xffffffff;
      final sum0 = _rotr(a, 2) ^ _rotr(a, 13) ^ _rotr(a, 22);
      final maj = (a & b) ^ (a & c) ^ (b & c);
      final t2 = (sum0 + maj) & 0xffffffff;

      h = g;
      g = f;
      f = e;
      e = (d + t1) & 0xffffffff;
      d = c;
      c = b;
      b = a;
      a = (t1 + t2) & 0xffffffff;
    }

    _h[0] = (_h[0] + a) & 0xffffffff;
    _h[1] = (_h[1] + b) & 0xffffffff;
    _h[2] = (_h[2] + c) & 0xffffffff;
    _h[3] = (_h[3] + d) & 0xffffffff;
    _h[4] = (_h[4] + e) & 0xffffffff;
    _h[5] = (_h[5] + f) & 0xffffffff;
    _h[6] = (_h[6] + g) & 0xffffffff;
    _h[7] = (_h[7] + h) & 0xffffffff;
  }
}

/// Computes the lowercase SHA-256 hex digest of [bytes].
String sha256Bytes(List<int> bytes) {
  final sink = Sha256Sink()..add(bytes);
  return sink.close();
}

/// Streams [file] and returns its lowercase SHA-256 hex digest.
Future<String> sha256File(File file) async {
  final sink = Sha256Sink();
  await for (final chunk in file.openRead()) {
    sink.add(chunk);
  }
  return sink.close();
}

Future<String> sha256FileInIsolate(String path) =>
    Isolate.run(() => sha256File(File(path)));

/// Thrown when the user cancels an active update download.
class AppUpdateCancelledException implements Exception {
  const AppUpdateCancelledException();

  @override
  String toString() => 'Update download cancelled.';
}

/// Thrown when `SHA256SUMS` verification fails for a downloaded asset.
class AppUpdateIntegrityException implements Exception {
  const AppUpdateIntegrityException(this.message);

  final String message;

  @override
  String toString() => message;
}

final RegExp _kGnuSumsLine = RegExp(r'^\s*([a-fA-F0-9]{64})\s+\*?(.+?)\s*$');

final RegExp _kBsdSumsLine = RegExp(
  r'^\s*SHA256\s*\((.+?)\)\s*=\s*([a-fA-F0-9]{64})\s*$',
  caseSensitive: false,
);

/// Parses an exact-filename SHA-256 entry from a `SHA256SUMS` manifest.
///
/// Matches exact filenames case-insensitively (stripping optional leading `./`)
/// and never uses substring matching.
String? parseSha256SumsLine(String manifest, String assetName) {
  final wanted = assetName.trim().toLowerCase();
  if (wanted.isEmpty) return null;

  for (final line in const LineSplitter().convert(manifest)) {
    final gnu = _kGnuSumsLine.firstMatch(line);
    if (gnu != null) {
      var candidate = gnu.group(2)!.trim();
      if (candidate.startsWith('./')) candidate = candidate.substring(2);
      if (candidate.toLowerCase() == wanted) {
        return gnu.group(1)!.toLowerCase();
      }
      continue;
    }
    final bsd = _kBsdSumsLine.firstMatch(line);
    if (bsd != null) {
      var candidate = bsd.group(1)!.trim();
      if (candidate.startsWith('./')) candidate = candidate.substring(2);
      if (candidate.toLowerCase() == wanted) {
        return bsd.group(2)!.toLowerCase();
      }
    }
  }
  return null;
}
