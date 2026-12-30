import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:agy_client/ui/widgets/sidecar_panel.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Uint8List _pngHeader(int width, int height) {
  final bytes = Uint8List(24);
  bytes.setRange(0, 8, const [137, 80, 78, 71, 13, 10, 26, 10]);
  bytes.setRange(8, 12, const [0, 0, 0, 13]);
  bytes.setRange(12, 16, 'IHDR'.codeUnits);
  final data = ByteData.sublistView(bytes, 16, 24);
  data.setUint32(0, width);
  data.setUint32(4, height);
  return bytes;
}

void main() {
  testWidgets(
    'Android screenshot taps are scaled and padded areas are ignored',
    (tester) async {
      final png = await tester.runAsync(() async {
        final recorder = ui.PictureRecorder();
        ui.Canvas(recorder).drawColor(Colors.black, BlendMode.src);
        final picture = recorder.endRecording();
        final image = await picture.toImage(100, 200);
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        image.dispose();
        picture.dispose();
        return bytes!.buffer.asUint8List();
      });
      final inputs = <(int, int)>[];
      await tester.runAsync(() async {
        await tester.pumpWidget(
          MaterialApp(
            home: Center(
              child: SizedBox(
                width: 200,
                height: 100,
                child: AndroidScreenPreview(
                  png: png!,
                  frameSize: const Size(100, 200),
                  onTap: (x, y) => inputs.add((x, y)),
                ),
              ),
            ),
          ),
        );
        final provider = tester.widget<Image>(find.byType(Image)).image;
        await precacheImage(provider, tester.element(find.byType(Image)));
      });
      await tester.pumpAndSettle();
      final frame = tester.getRect(find.byType(Image));
      expect(frame.size, const Size(50, 100));
      await tester.tapAt(frame.centerLeft.translate(-1, 0));
      expect(inputs, isEmpty);
      await tester.tapAt(frame.centerLeft.translate(1, 0));
      await tester.tapAt(frame.bottomRight.translate(-0.2, -0.2));
      expect(inputs, [(2, 100), (99, 199)]);
    },
  );

  test('PNG 8-byte signature validation rejects partial or spoofed headers', () {
    final valid = _pngHeader(1080, 2400);
    expect(hasPngSignature(valid), isTrue);
    expect(parsePngFrameSize(valid), const Size(1080, 2400));

    for (var i = 0; i < 8; i++) {
      final mutated = Uint8List.fromList(valid)..[i] ^= 0xff;
      expect(hasPngSignature(mutated), isFalse, reason: 'byte $i mutated');
      expect(parsePngFrameSize(mutated), isNull, reason: 'byte $i mutated');
    }

    expect(hasPngSignature(valid.sublist(0, 7)), isFalse);
    expect(parsePngFrameSize(valid.sublist(0, 23)), isNull);
    expect(parsePngFrameSize(_pngHeader(0, 200)), isNull);
    expect(parsePngFrameSize(_pngHeader(100, 0)), isNull);
  });

  test('mapScreenPreviewTap clamps boundary rounding into valid pixel range', () {
    expect(
      mapScreenPreviewTap(
        Offset.zero,
        const Size(50, 100),
        const Size(100, 200),
      ),
      (0, 0),
    );
    expect(
      mapScreenPreviewTap(
        const Offset(49.99999999999999, 99.99999999999999),
        const Size(50, 100),
        const Size(100, 200),
      ),
      (99, 199),
    );
    expect(
      mapScreenPreviewTap(
        const Offset(-0.01, 10),
        const Size(50, 100),
        const Size(100, 200),
      ),
      isNull,
    );
    expect(
      mapScreenPreviewTap(
        const Offset(50, 100),
        const Size(50, 100),
        const Size(100, 200),
      ),
      isNull,
    );
    expect(
      mapScreenPreviewTap(Offset.zero, Size.zero, const Size(100, 200)),
      isNull,
    );
    expect(
      mapScreenPreviewTap(Offset.zero, const Size(50, 100), Size.zero),
      isNull,
    );
  });

  testWidgets(
    'gaplessPlayback is enabled and GestureDetector is mounted before first frame',
    (tester) async {
      final png = await tester.runAsync(() async {
        final recorder = ui.PictureRecorder();
        ui.Canvas(recorder).drawColor(Colors.black, BlendMode.src);
        final picture = recorder.endRecording();
        final image = await picture.toImage(100, 200);
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        image.dispose();
        picture.dispose();
        return bytes!.buffer.asUint8List();
      });
      final inputs = <(int, int)>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: SizedBox(
              width: 200,
              height: 100,
              child: AndroidScreenPreview(
                png: png!,
                frameSize: const Size(100, 200),
                onTap: (x, y) => inputs.add((x, y)),
              ),
            ),
          ),
        ),
      );

      final imageWidget = tester.widget<Image>(find.byType(Image));
      expect(imageWidget.gaplessPlayback, isTrue);
      expect(imageWidget.errorBuilder, isNotNull);
      final gestureFinder = find.descendant(
        of: find.byType(AndroidScreenPreview),
        matching: find.byType(GestureDetector),
      );
      expect(gestureFinder, findsOneWidget);
      await tester.tapAt(tester.getCenter(gestureFinder));
      expect(inputs, [(50, 100)]);
    },
  );

  testWidgets(
    'corrupt PNG with valid signature uses errorBuilder and keeps GestureDetector mounted',
    (tester) async {
      final corruptPng = _pngHeader(100, 200);
      final inputs = <(int, int)>[];
      await tester.runAsync(() async {
        await tester.pumpWidget(
          MaterialApp(
            home: Center(
              child: SizedBox(
                width: 200,
                height: 100,
                child: AndroidScreenPreview(
                  png: corruptPng,
                  frameSize: const Size(100, 200),
                  onTap: (x, y) => inputs.add((x, y)),
                ),
              ),
            ),
          ),
        );
        final imageFinder = find.byType(Image);
        expect(imageFinder, findsOneWidget);
        final provider = tester.widget<Image>(imageFinder).image;
        await precacheImage(
          provider,
          tester.element(imageFinder),
          onError: (_, _) {},
        );
      });
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.byIcon(Symbols.broken_image_rounded), findsOneWidget);
      final gestureFinder = find.descendant(
        of: find.byType(AndroidScreenPreview),
        matching: find.byType(GestureDetector),
      );
      expect(gestureFinder, findsOneWidget);
      await tester.tapAt(tester.getCenter(gestureFinder));
      expect(inputs, [(50, 100)]);
    },
  );

  testWidgets(
    'invalid 8-byte PNG signature renders fallback without decoding Image and keeps GestureDetector mounted',
    (tester) async {
      final badSig = _pngHeader(100, 200)..[0] = 0x00;
      final inputs = <(int, int)>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: SizedBox(
              width: 200,
              height: 100,
              child: AndroidScreenPreview(
                png: badSig,
                frameSize: const Size(100, 200),
                onTap: (x, y) => inputs.add((x, y)),
              ),
            ),
          ),
        ),
      );

      expect(tester.takeException(), isNull);
      expect(find.byType(Image), findsNothing);
      expect(find.byIcon(Symbols.broken_image_rounded), findsOneWidget);
      final gestureFinder = find.descendant(
        of: find.byType(AndroidScreenPreview),
        matching: find.byType(GestureDetector),
      );
      expect(gestureFinder, findsOneWidget);
      expect(tester.getRect(gestureFinder).size, const Size(50, 100));
      await tester.tapAt(tester.getCenter(gestureFinder));
      expect(inputs, [(50, 100)]);
    },
  );
}
