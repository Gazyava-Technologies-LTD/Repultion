import 'dart:collection' show LinkedHashMap;
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

// ignore: depend_on_referenced_packages
import 'package:meta/meta.dart' show visibleForTesting;

import 'parsing.dart';

typedef _Base64CacheKey = ({
  int length,
  int hash1,
  int hash2,
  int first,
  int middle,
  int last,
});

final _base64DecodeCache = <_Base64CacheKey, Uint8List>{};
final _base64KeyByString = LinkedHashMap<String, _Base64CacheKey>.identity();
final _base64StringsByKey = <_Base64CacheKey, List<String>>{};

const _base64CacheMaxEntries = 64;

const _base64CacheMaxBytes = 8 * 1024 * 1024;

const _base64CacheMaxPayload = 3 * 1024 * 1024;

const _base64MaxAliasesPerKey = 2;

// Cap ASCII base64 strings retained by _base64KeyByString (1 byte per code unit).
const _base64KeyStringMaxBytes = 8 * 1024 * 1024;

var _base64CacheBytes = 0;
var _base64KeyStringBytes = 0;

class _LargeAttachmentEntry {
  _LargeAttachmentEntry({
    required this.bytes,
    required this.byteLength,
    required this.sourceLength,
    required this.generation,
    required this.source,
  });

  Uint8List? bytes;
  final int byteLength;
  final int sourceLength;
  final int generation;
  String? source;
}

// Dart forbids Expando/WeakReference on String, so large images (> 3 MiB) are
// cached via an Expando on PendingAttachment backed by a byte-bounded LRU map
// keyed by string identity (no FNV scan over multi-MB payloads).
// Total cap counts both decoded bytes and ASCII base64 source code units so a
// single 15–16 MiB attachment fits without retaining ~75 MiB across entries.
final _largeAttachmentExpando = Expando<_LargeAttachmentEntry>();
final _largeAttachmentByString =
    LinkedHashMap<String, _LargeAttachmentEntry>.identity();
const _largeAttachmentCacheMaxEntries = 8;
const _largeAttachmentCacheMaxBytes = 32 * 1024 * 1024;
const _largeAttachmentCacheMaxTotalBytes = 40 * 1024 * 1024;
const _largeAttachmentCacheMaxPayload = 16 * 1024 * 1024;
var _largeAttachmentCacheBytes = 0;
var _largeAttachmentSourceBytes = 0;
var _largeAttachmentCacheGeneration = 0;

var _base64KeyComputeCount = 0;
var _base64DecodeCount = 0;

int _estimateBase64DecodedBytes(String b64) {
  final len = b64.length;
  if (len == 0) return 0;
  var padding = 0;
  if (b64.endsWith('==')) {
    padding = 2;
  } else if (b64.endsWith('=')) {
    padding = 1;
  }
  final est = (len * 3) ~/ 4 - padding;
  return est < 0 ? 0 : est;
}

_Base64CacheKey _base64CacheKey(String data) {
  _base64KeyComputeCount++;
  // Hash code units directly; identity maps retain bounded references to recent inputs.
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

void _forgetBase64Alias(String alias, [_Base64CacheKey? knownKey]) {
  final key = _base64KeyByString.remove(alias);
  if (key == null) return;
  _base64KeyStringBytes -= alias.length;
  final targetKey = knownKey ?? key;
  final aliases = _base64StringsByKey[targetKey];
  if (aliases != null) {
    aliases.removeWhere((s) => identical(s, alias));
    if (aliases.isEmpty) {
      _base64StringsByKey.remove(targetKey);
    }
  }
}

void _rememberBase64Key(String data, _Base64CacheKey key) {
  if (_base64KeyByString.containsKey(data)) {
    _base64KeyByString.remove(data);
    _base64KeyByString[data] = key;
    final aliases = _base64StringsByKey[key];
    if (aliases != null && aliases.length > 1) {
      aliases.removeWhere((s) => identical(s, data));
      aliases.add(data);
    }
    return;
  }
  if (data.length > _base64KeyStringMaxBytes) return;
  final existing = _base64StringsByKey[key];
  if (existing != null) {
    while (existing.length >= _base64MaxAliasesPerKey) {
      _forgetBase64Alias(existing.first, key);
    }
  }
  while (_base64KeyByString.isNotEmpty &&
      _base64KeyStringBytes + data.length > _base64KeyStringMaxBytes) {
    _forgetBase64Alias(_base64KeyByString.keys.first);
  }
  _base64StringsByKey.putIfAbsent(key, () => <String>[]).add(data);
  _base64KeyByString[data] = key;
  _base64KeyStringBytes += data.length;
}

void _evictOldestBase64Entry() {
  final oldestKey = _base64DecodeCache.keys.first;
  final oldest = _base64DecodeCache.remove(oldestKey)!;
  _base64CacheBytes -= oldest.buffer.lengthInBytes;
  final aliases = _base64StringsByKey.remove(oldestKey);
  if (aliases != null) {
    for (final s in aliases) {
      if (_base64KeyByString.remove(s) != null) {
        _base64KeyStringBytes -= s.length;
      }
    }
  }
}

void clearBase64DecodeCache() {
  _base64DecodeCache.clear();
  _base64CacheBytes = 0;
  _base64KeyByString.clear();
  _base64StringsByKey.clear();
  _base64KeyStringBytes = 0;
  for (final entry in _largeAttachmentByString.values) {
    entry.bytes = null;
    entry.source = null;
  }
  _largeAttachmentByString.clear();
  _largeAttachmentCacheBytes = 0;
  _largeAttachmentSourceBytes = 0;
  _largeAttachmentCacheGeneration++;
}

@visibleForTesting
int get base64DecodeCacheEntryCount => _base64DecodeCache.length;

@visibleForTesting
int get base64DecodeCacheBytes => _base64CacheBytes;

@visibleForTesting
int get base64KeyStringBytes => _base64KeyStringBytes;

@visibleForTesting
Iterable<Object> get base64DecodeCacheKeys => _base64DecodeCache.keys;

@visibleForTesting
int get largeAttachmentCacheEntryCount => _largeAttachmentByString.length;

@visibleForTesting
int get largeAttachmentCacheBytes => _largeAttachmentCacheBytes;

@visibleForTesting
int get largeAttachmentSourceBytes => _largeAttachmentSourceBytes;

@visibleForTesting
int get base64KeyComputeCount => _base64KeyComputeCount;

@visibleForTesting
int get base64DecodeCount => _base64DecodeCount;

@visibleForTesting
void resetBase64DebugCounters() {
  _base64KeyComputeCount = 0;
  _base64DecodeCount = 0;
}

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

/// Parses pixel dimensions from PNG, JPEG, GIF, BMP, or WebP headers without
/// decoding the full image bitmap. Returns `null` for unsupported or malformed
/// payloads.
({int width, int height})? readImageDimensions(Uint8List bytes) {
  final len = bytes.length;
  if (len < 10) return null;

  // PNG: 8-byte signature + IHDR chunk (width at 16, height at 20, BE u32).
  if (len >= 24 &&
      bytes[0] == 0x89 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x4E &&
      bytes[3] == 0x47 &&
      bytes[4] == 0x0D &&
      bytes[5] == 0x0A &&
      bytes[6] == 0x1A &&
      bytes[7] == 0x0A &&
      bytes[12] == 0x49 &&
      bytes[13] == 0x48 &&
      bytes[14] == 0x44 &&
      bytes[15] == 0x52) {
    final bd = ByteData.sublistView(bytes, 16, 24);
    final w = bd.getUint32(0, Endian.big);
    final h = bd.getUint32(4, Endian.big);
    if (w > 0 && h > 0) return (width: w, height: h);
    return null;
  }

  // GIF: GIF87a / GIF89a (width at 6, height at 8, LE u16).
  if (len >= 10 &&
      bytes[0] == 0x47 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x38 &&
      (bytes[4] == 0x37 || bytes[4] == 0x39) &&
      bytes[5] == 0x61) {
    final bd = ByteData.sublistView(bytes, 6, 10);
    final w = bd.getUint16(0, Endian.little);
    final h = bd.getUint16(2, Endian.little);
    if (w > 0 && h > 0) return (width: w, height: h);
    return null;
  }

  // BMP: 'BM' header (width at 18, height at 22, LE i32; negative height = top-down).
  if (len >= 26 && bytes[0] == 0x42 && bytes[1] == 0x4D) {
    final bd = ByteData.sublistView(bytes, 18, 26);
    final w = bd.getInt32(0, Endian.little).abs();
    final h = bd.getInt32(4, Endian.little).abs();
    if (w > 0 && h > 0) return (width: w, height: h);
    return null;
  }

  // WebP: RIFF....WEBP (VP8X / VP8L / VP8 ).
  if (len >= 25 &&
      bytes[0] == 0x52 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x46 &&
      bytes[8] == 0x57 &&
      bytes[9] == 0x45 &&
      bytes[10] == 0x42 &&
      bytes[11] == 0x50) {
    final c0 = bytes[12];
    final c1 = bytes[13];
    final c2 = bytes[14];
    final c3 = bytes[15];
    if (len >= 30 && c0 == 0x56 && c1 == 0x50 && c2 == 0x38 && c3 == 0x58) {
      // VP8X: 24-bit LE (w-1) at 24..27, (h-1) at 27..30.
      final w = 1 + (bytes[24] | (bytes[25] << 8) | (bytes[26] << 16));
      final h = 1 + (bytes[27] | (bytes[28] << 8) | (bytes[29] << 16));
      if (w > 0 && h > 0) return (width: w, height: h);
      return null;
    }
    if (c0 == 0x56 && c1 == 0x50 && c2 == 0x38 && c3 == 0x4C) {
      // VP8L: signature 0x2F at 20, packed 14-bit w-1 & h-1 at 21..25.
      if (bytes[20] != 0x2F) return null;
      final bits = ByteData.sublistView(bytes, 21, 25).getUint32(0, Endian.little);
      final w = 1 + (bits & 0x3FFF);
      final h = 1 + ((bits >> 14) & 0x3FFF);
      if (w > 0 && h > 0) return (width: w, height: h);
      return null;
    }
    if (len >= 30 && c0 == 0x56 && c1 == 0x50 && c2 == 0x38 && c3 == 0x20) {
      // VP8 : frame tag + start code 9D 01 2A at 23..26, LE u16 dimensions at 26..30.
      if (bytes[23] == 0x9D && bytes[24] == 0x01 && bytes[25] == 0x2A) {
        final bd = ByteData.sublistView(bytes, 26, 30);
        final w = bd.getUint16(0, Endian.little) & 0x3FFF;
        final h = bd.getUint16(2, Endian.little) & 0x3FFF;
        if (w > 0 && h > 0) return (width: w, height: h);
      }
      return null;
    }
  }

  // JPEG: SOI (FF D8), scan segments until SOF marker.
  if (len >= 4 && bytes[0] == 0xFF && bytes[1] == 0xD8) {
    var i = 2;
    while (i + 1 < len) {
      if (bytes[i] != 0xFF) {
        i++;
        continue;
      }
      while (i < len && bytes[i] == 0xFF) {
        i++;
      }
      if (i >= len) return null;
      final marker = bytes[i++];
      if (marker == 0xD9 || marker == 0xDA || marker == 0x00) return null;
      if (marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7)) continue;
      if (i + 2 > len) return null;
      final segLen = (bytes[i] << 8) | bytes[i + 1];
      if (segLen < 2 || i + segLen > len) return null;
      final isSof =
          (marker >= 0xC0 && marker <= 0xC3) ||
          (marker >= 0xC5 && marker <= 0xC7) ||
          (marker >= 0xC9 && marker <= 0xCB) ||
          (marker >= 0xCD && marker <= 0xCF);
      if (isSof) {
        if (segLen < 7) return null;
        final h = (bytes[i + 3] << 8) | bytes[i + 4];
        final w = (bytes[i + 5] << 8) | bytes[i + 6];
        if (w > 0 && h > 0) return (width: w, height: h);
        return null;
      }
      i += segLen;
    }
  }

  return null;
}

/// Computes crisp, aspect-ratio-safe `cacheWidth` / `cacheHeight` hints for a
/// thumbnail so wide screenshots and tall portraits are never decoded at ~16–48px.
({int? cacheWidth, int? cacheHeight}) thumbnailCacheExtent(
  Uint8List bytes,
  double logicalSize,
  double devicePixelRatio, {
  int minPx = 256,
  int maxShortSidePx = 512,
  int maxLongSidePx = 1600,
}) {
  final safeDpr = devicePixelRatio.isFinite && devicePixelRatio > 0
      ? devicePixelRatio
      : 1.0;
  final safeSize = logicalSize.isFinite && logicalSize > 0 ? logicalSize : 64.0;
  final targetShort = (safeSize * safeDpr * 2)
      .clamp(minPx.toDouble(), maxShortSidePx.toDouble())
      .ceil();
  final dims = readImageDimensions(bytes);
  if (dims == null || dims.width <= 0 || dims.height <= 0) {
    return (cacheWidth: targetShort, cacheHeight: null);
  }
  if (dims.width <= dims.height) {
    final desiredW = math.min(dims.width, targetShort);
    final scaledH = desiredW * dims.height / dims.width;
    if (scaledH > maxLongSidePx) {
      return (cacheWidth: null, cacheHeight: maxLongSidePx);
    }
    return (cacheWidth: desiredW, cacheHeight: null);
  }
  final desiredH = math.min(dims.height, targetShort);
  final scaledW = desiredH * dims.width / dims.height;
  if (scaledW > maxLongSidePx) {
    return (cacheWidth: maxLongSidePx, cacheHeight: null);
  }
  return (cacheWidth: null, cacheHeight: desiredH);
}

/// Decodes a base64 image payload with a bounded LRU cache so Flutter builds
/// never re-decode large PNG/JPEG attachments on every frame or keystroke.
Uint8List? decodeBase64Cached(String b64) {
  if (b64.isEmpty) return null;
  // Skip FNV scanning when the decoded payload cannot fit in this cache.
  if (_estimateBase64DecodedBytes(b64) > _base64CacheMaxPayload) {
    try {
      _base64DecodeCount++;
      return base64Decode(b64);
    } catch (_) {
      return null;
    }
  }
  final key = _base64KeyByString[b64] ?? _base64CacheKey(b64);
  final hit = _base64DecodeCache.remove(key);
  if (hit != null) {
    _base64DecodeCache[key] = hit;
    _rememberBase64Key(b64, key);
    return hit;
  }
  try {
    _base64DecodeCount++;
    final decoded = base64Decode(b64);
    final bytes = decoded.buffer.lengthInBytes;
    if (bytes <= _base64CacheMaxPayload) {
      while (_base64DecodeCache.length >= _base64CacheMaxEntries ||
          _base64CacheBytes + bytes > _base64CacheMaxBytes) {
        _evictOldestBase64Entry();
      }
      _base64DecodeCache[key] = decoded;
      _base64CacheBytes += bytes;
      _rememberBase64Key(b64, key);
    }
    return decoded;
  } catch (_) {
    return null;
  }
}

/// Decodes a [PendingAttachment] base64 payload, caching both small payloads
/// (via [decodeBase64Cached] with identity-cached keys) and large payloads
/// (> 3 MiB up to 16 MiB) in a byte-bounded LRU backed by an [Expando] on
/// [attachment] so rebuilds return the identical [Uint8List] without FNV scans.
Uint8List? decodeAttachmentBase64Cached(PendingAttachment attachment) {
  final b64 = attachment.base64Data;
  if (b64.isEmpty) return null;
  if (_estimateBase64DecodedBytes(b64) <= _base64CacheMaxPayload) {
    return decodeBase64Cached(b64);
  }
  final expandoHit = _largeAttachmentExpando[attachment];
  if (expandoHit != null &&
      expandoHit.generation == _largeAttachmentCacheGeneration &&
      expandoHit.bytes != null &&
      expandoHit.source != null) {
    _largeAttachmentByString.remove(expandoHit.source);
    _largeAttachmentByString[expandoHit.source!] = expandoHit;
    return expandoHit.bytes;
  }
  final stringHit = _largeAttachmentByString.remove(b64);
  if (stringHit != null && stringHit.bytes != null) {
    _largeAttachmentByString[b64] = stringHit;
    _largeAttachmentExpando[attachment] = stringHit;
    return stringHit.bytes;
  }
  try {
    _base64DecodeCount++;
    final decoded = base64Decode(b64);
    final bytes = decoded.buffer.lengthInBytes;
    final sourceBytes = b64.length;
    if (bytes <= _largeAttachmentCacheMaxPayload &&
        bytes <= _largeAttachmentCacheMaxBytes &&
        bytes + sourceBytes <= _largeAttachmentCacheMaxTotalBytes) {
      while (_largeAttachmentByString.isNotEmpty &&
          (_largeAttachmentByString.length >= _largeAttachmentCacheMaxEntries ||
              _largeAttachmentCacheBytes + bytes >
                  _largeAttachmentCacheMaxBytes ||
              _largeAttachmentCacheBytes +
                      _largeAttachmentSourceBytes +
                      bytes +
                      sourceBytes >
                  _largeAttachmentCacheMaxTotalBytes)) {
        final oldestKey = _largeAttachmentByString.keys.first;
        final oldest = _largeAttachmentByString.remove(oldestKey)!;
        _largeAttachmentCacheBytes -= oldest.byteLength;
        _largeAttachmentSourceBytes -= oldest.sourceLength;
        oldest.bytes = null;
        oldest.source = null;
      }
      final entry = _LargeAttachmentEntry(
        bytes: decoded,
        byteLength: bytes,
        sourceLength: sourceBytes,
        generation: _largeAttachmentCacheGeneration,
        source: b64,
      );
      _largeAttachmentByString[b64] = entry;
      _largeAttachmentCacheBytes += bytes;
      _largeAttachmentSourceBytes += sourceBytes;
      _largeAttachmentExpando[attachment] = entry;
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
    this.uri,
  });

  final String name;
  final String mimeType;
  final String base64Data;
  final String? filePath;
  final String? uri;

  bool get isImage {
    final normalized = mimeType.trim().toLowerCase();
    return normalized.startsWith('image/') &&
        !normalized.startsWith('image/svg+xml');
  }

  String? get effectiveUri {
    final rawUri = uri?.trim() ?? '';
    if (rawUri.isNotEmpty) return rawUri;
    final rawPath = filePath?.trim() ?? '';
    if (rawPath.isEmpty) return null;
    final parsed = Uri.tryParse(rawPath);
    if (parsed != null && parsed.hasScheme && parsed.scheme.length > 1) {
      return rawPath;
    }
    return pathToFileUri(rawPath);
  }

  bool get hasSendableMedia =>
      base64Data.trim().isNotEmpty || effectiveUri != null;

  Map<String, dynamic> toMediaJson() {
    final trimmedData = base64Data.trim();
    final resolvedUri = effectiveUri;
    return {
      'mimeType': mimeType,
      if (trimmedData.isNotEmpty)
        'inlineData': trimmedData
      else
        'uri': ?resolvedUri,
      if (name.isNotEmpty) 'description': name,
    };
  }
}
