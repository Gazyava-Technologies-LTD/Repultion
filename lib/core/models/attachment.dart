import 'dart:convert';
import 'dart:typed_data';

// ignore: depend_on_referenced_packages
import 'package:meta/meta.dart' show visibleForTesting;

typedef _Base64CacheKey = ({
  int length,
  int hash1,
  int hash2,
  int first,
  int middle,
  int last,
});

final _base64DecodeCache = <_Base64CacheKey, Uint8List>{};

const _base64CacheMaxEntries = 64;

const _base64CacheMaxBytes = 8 * 1024 * 1024;

const _base64CacheMaxPayload = 3 * 1024 * 1024;

var _base64CacheBytes = 0;

_Base64CacheKey _base64CacheKey(String data) {
  // Hash code units directly so the cache never owns a copy of the input.
  var hash1 = 0xcbf29ce484222325;
  var hash2 = 0x9e3779b97f4a7c15;
  for (var i = 0; i < data.length; i++) {
    final unit = data.codeUnitAt(i);
    hash1 = (hash1 ^ unit) * 0x100000001b3;
    hash2 = (hash2 + unit) * 0xc6a4a7935bd1e995;
    hash2 ^= hash2 >>> 47;
  }
  return (
    length: data.length,
    hash1: hash1,
    hash2: hash2,
    first: data.codeUnitAt(0),
    middle: data.codeUnitAt(data.length ~/ 2),
    last: data.codeUnitAt(data.length - 1),
  );
}

void clearBase64DecodeCache() {
  _base64DecodeCache.clear();
  _base64CacheBytes = 0;
}

@visibleForTesting
int get base64DecodeCacheEntryCount => _base64DecodeCache.length;

@visibleForTesting
int get base64DecodeCacheBytes => _base64CacheBytes;

@visibleForTesting
Iterable<Object> get base64DecodeCacheKeys => _base64DecodeCache.keys;

int? boundedImageCachePxForDpr(
  double logicalPx,
  double devicePixelRatio, {
  int maxPx = 1920,
}) {
  if (!logicalPx.isFinite ||
      logicalPx <= 0 ||
      !devicePixelRatio.isFinite ||
      devicePixelRatio <= 0 ||
      maxPx <= 0) {
    return null;
  }
  return (logicalPx * devicePixelRatio).clamp(1.0, maxPx.toDouble()).ceil();
}

/// Decodes a base64 image payload with a bounded LRU cache so Flutter builds
/// never re-decode large PNG/JPEG attachments on every frame or keystroke.
Uint8List? decodeBase64Cached(String b64) {
  if (b64.isEmpty) return null;
  final key = _base64CacheKey(b64);
  final hit = _base64DecodeCache.remove(key);
  if (hit != null) {
    _base64DecodeCache[key] = hit;
    return hit;
  }
  try {
    final decoded = base64Decode(b64);
    final bytes = decoded.buffer.lengthInBytes;
    if (bytes <= _base64CacheMaxPayload) {
      while (_base64DecodeCache.length >= _base64CacheMaxEntries ||
          _base64CacheBytes + bytes > _base64CacheMaxBytes) {
        final oldest = _base64DecodeCache.remove(_base64DecodeCache.keys.first)!;
        _base64CacheBytes -= oldest.buffer.lengthInBytes;
      }
      _base64DecodeCache[key] = decoded;
      _base64CacheBytes += bytes;
    }
    return decoded;
  } catch (_) {
    return null;
  }
}

class PendingAttachment {
  const PendingAttachment({
    required this.name,
    required this.mimeType,
    required this.base64Data,
    this.filePath,
  });

  final String name;
  final String mimeType;
  final String base64Data;
  final String? filePath;

  bool get isImage => mimeType.startsWith('image/');

  Map<String, dynamic> toMediaJson() => {
        'mimeType': mimeType,
        'inlineData': base64Data,
        if (name.isNotEmpty) 'description': name,
      };
}
