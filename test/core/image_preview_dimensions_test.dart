import 'dart:typed_data';

import 'package:agy_client/core/models.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _pngBytes(int width, int height) {
  final out = Uint8List(24);
  out.setRange(0, 8, const [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);
  out.setRange(12, 16, const [0x49, 0x48, 0x44, 0x52]); // IHDR
  final bd = ByteData.sublistView(out, 16, 24);
  bd.setUint32(0, width, Endian.big);
  bd.setUint32(4, height, Endian.big);
  return out;
}

Uint8List _gifBytes(int width, int height) {
  final out = Uint8List(10);
  out.setRange(0, 6, const [0x47, 0x49, 0x46, 0x38, 0x39, 0x61]); // GIF89a
  final bd = ByteData.sublistView(out, 6, 10);
  bd.setUint16(0, width, Endian.little);
  bd.setUint16(2, height, Endian.little);
  return out;
}

Uint8List _bmpBytes(int width, int height) {
  final out = Uint8List(26);
  out[0] = 0x42;
  out[1] = 0x4D;
  final bd = ByteData.sublistView(out, 18, 26);
  bd.setInt32(0, width, Endian.little);
  bd.setInt32(4, height, Endian.little);
  return out;
}

Uint8List _jpegBytes(int width, int height) {
  final out = Uint8List.fromList([
    0xFF, 0xD8, // SOI
    0xFF, 0xE0, 0x00, 0x04, 0x00, 0x00, // APP0 dummy
    0xFF, 0xC0, 0x00, 0x0B, 0x08, // SOF0, len 11, precision 8
    (height >> 8) & 0xFF, height & 0xFF,
    (width >> 8) & 0xFF, width & 0xFF,
    0x01, 0x01, 0x11, 0x00,
    0xFF, 0xD9,
  ]);
  return out;
}

Uint8List _webpVp8xBytes(int width, int height) {
  final out = Uint8List(30);
  out.setRange(0, 4, const [0x52, 0x49, 0x46, 0x46]); // RIFF
  out.setRange(8, 12, const [0x57, 0x45, 0x42, 0x50]); // WEBP
  out.setRange(12, 16, const [0x56, 0x50, 0x38, 0x58]); // VP8X
  final wm1 = width - 1;
  final hm1 = height - 1;
  out[24] = wm1 & 0xFF;
  out[25] = (wm1 >> 8) & 0xFF;
  out[26] = (wm1 >> 16) & 0xFF;
  out[27] = hm1 & 0xFF;
  out[28] = (hm1 >> 8) & 0xFF;
  out[29] = (hm1 >> 16) & 0xFF;
  return out;
}

Uint8List _webpVp8lBytes(int width, int height) {
  final out = Uint8List(25);
  out.setRange(0, 4, const [0x52, 0x49, 0x46, 0x46]);
  out.setRange(8, 12, const [0x57, 0x45, 0x42, 0x50]);
  out.setRange(12, 16, const [0x56, 0x50, 0x38, 0x4C]); // VP8L
  out[20] = 0x2F;
  final packed = ((width - 1) & 0x3FFF) | (((height - 1) & 0x3FFF) << 14);
  ByteData.sublistView(out, 21, 25).setUint32(0, packed, Endian.little);
  return out;
}

Uint8List _webpVp8LossyBytes(int width, int height) {
  final out = Uint8List(30);
  out.setRange(0, 4, const [0x52, 0x49, 0x46, 0x46]);
  out.setRange(8, 12, const [0x57, 0x45, 0x42, 0x50]);
  out.setRange(12, 16, const [0x56, 0x50, 0x38, 0x20]); // VP8
  out.setRange(23, 26, const [0x9D, 0x01, 0x2A]);
  final bd = ByteData.sublistView(out, 26, 30);
  bd.setUint16(0, width, Endian.little);
  bd.setUint16(2, height, Endian.little);
  return out;
}

void main() {
  test('readImageDimensions parses PNG, JPEG, GIF, BMP, and WebP headers', () {
    expect(readImageDimensions(_pngBytes(1920, 1080)), (width: 1920, height: 1080));
    expect(readImageDimensions(_jpegBytes(1080, 2400)), (width: 1080, height: 2400));
    expect(readImageDimensions(_gifBytes(640, 480)), (width: 640, height: 480));
    expect(readImageDimensions(_bmpBytes(800, -600)), (width: 800, height: 600));
    expect(readImageDimensions(_webpVp8xBytes(2560, 1440)), (width: 2560, height: 1440));
    expect(readImageDimensions(_webpVp8lBytes(512, 1024)), (width: 512, height: 1024));
    expect(readImageDimensions(_webpVp8LossyBytes(1280, 720)), (width: 1280, height: 720));
    expect(readImageDimensions(Uint8List(0)), isNull);
    expect(readImageDimensions(Uint8List.fromList([1, 2, 3, 4])), isNull);
    expect(readImageDimensions(Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xD9])), isNull);
  });

  test('thumbnailCacheExtent keeps wide and tall previews crisp without upscaling tiny images', () {
    final tall = thumbnailCacheExtent(_pngBytes(400, 1200), 64, 1.0);
    expect(tall.cacheWidth, 256);
    expect(tall.cacheHeight, isNull);

    final ultraTall = thumbnailCacheExtent(_pngBytes(300, 4000), 64, 1.0);
    expect(ultraTall.cacheWidth, isNull);
    expect(ultraTall.cacheHeight, 1600);

    final wide = thumbnailCacheExtent(_pngBytes(1920, 480), 64, 1.0);
    expect(wide.cacheHeight, 256);
    expect(wide.cacheWidth, isNull);

    final ultraWide = thumbnailCacheExtent(_pngBytes(4000, 300), 64, 1.0);
    expect(ultraWide.cacheWidth, 1600);
    expect(ultraWide.cacheHeight, isNull);

    final tiny = thumbnailCacheExtent(_pngBytes(32, 32), 64, 1.0);
    expect(tiny.cacheWidth, 32);
    expect(tiny.cacheHeight, isNull);

    final unknown = thumbnailCacheExtent(Uint8List(4), 64, 1.0);
    expect(unknown.cacheWidth, 256);
    expect(unknown.cacheHeight, isNull);
  });
}
