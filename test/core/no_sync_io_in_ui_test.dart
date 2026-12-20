import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:agy_client/core/agy_controller.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/widgets/editor_tools.dart';
import 'package:agy_client/ui/widgets/swarm_panel.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';

final _syncIoCall = RegExp(
  r'\b(existsSync|readAsBytesSync|readAsStringSync|listSync|statSync|typeSync|'
  r'writeAsStringSync|writeAsBytesSync|createSync|deleteSync|renameSync|copySync)'
  r'\s*\(',
);

void main() {
  test('lib/ui contains no synchronous filesystem calls', () async {
    final violations = <String>[];
    await for (final entity in Directory('lib/ui').list(recursive: true)) {
      if (entity is! File || !entity.path.endsWith('.dart')) continue;
      final code = _stripNonCode(await entity.readAsString());
      for (final match in _syncIoCall.allMatches(code)) {
        final line = '\n'.allMatches(code.substring(0, match.start)).length + 1;
        violations.add('${entity.path}:$line: ${match[1]}');
      }
    }

    expect(violations, isEmpty, reason: violations.join('\n'));
  });

  test('scanner preserves executable calls and their positions', () {
    const source = r"""
// existsSync()
/* readAsBytesSync() /* statSync() */ listSync() */
var quoted = 'ignore existsSync() and an escaped quote: \'';
var raw = r'ignore ${file.deleteSync()}';
var triple = '''ignore createSync()
and renameSync()''';
var interpolated = 'value: ${f({'key': "ignore copySync()"}).typeSync()}';
file.readAsStringSync /* explanation */ ();
""";
    final code = _stripNonCode(source);

    expect(code.length, source.length);
    final matches = _syncIoCall.allMatches(code).toList();
    expect(matches.map((match) => match[1]), ['typeSync', 'readAsStringSync']);
    expect(matches.last.start, source.indexOf('readAsStringSync'));
  });

  testWidgets('Review loads visible image diffs asynchronously', (
    tester,
  ) async {
    final files = [
      for (final name in ['visible.png', 'middle.png', 'missing.png'])
        _ReviewFile(name),
    ];
    final controller = _ReviewController([
      for (final file in files) FileDiffItem(uri: file.path),
    ]);
    addTearDown(controller.dispose);
    final visible = files.first;
    final missing = files.last;
    VisualImageDiffCard card(_ReviewFile file) => tester
        .widgetList<VisualImageDiffCard>(find.byType(VisualImageDiffCard))
        .singleWhere((card) => card.fileName == file.path);

    final outsideOverrides = Zone.current;
    await IOOverrides.runZoned(
      () async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: InspectorPanel(
                controller: controller,
                activeTab: InspectorTab.diffs,
                onTabChanged: (_) {},
                onClose: () {},
              ),
            ),
          ),
        );
        expect(visible.stats, 1);
        expect(missing.stats, 0);
        expect(card(visible).afterBytes, isNull);

        visible.pendingStat.complete(_ImageStat(FileSystemEntityType.file));
        await tester.pump();
        expect(visible.reads, 1);
        expect(card(visible).afterBytes, isNull);

        final png = base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYPj/HwADAgH/5ncLrgAAAABJRU5ErkJggg==',
        );
        visible.pendingBytes.complete(png);
        await tester.pump();
        await tester.pump();
        expect(card(visible).afterBytes, same(png));

        final scroll = tester
            .widget<CustomScrollView>(find.byType(CustomScrollView))
            .controller!
            .position;
        scroll.jumpTo(scroll.maxScrollExtent);
        await tester.pump();
        expect(missing.stats, 1);
        missing.pendingStat.complete(_ImageStat(FileSystemEntityType.file));
        await tester.pump();
        expect(missing.reads, 1);
        missing.pendingBytes.completeError(
          const FileSystemException('Missing'),
        );
        await tester.pump();
        expect(card(missing).afterBytes, isNull);
        expect(tester.takeException(), isNull);

        scroll.jumpTo(0);
        await tester.pump();
        await tester.pump();
        expect(visible.stats, 2);
        expect(visible.reads, 1);
        expect(card(visible).afterBytes, same(png));
      },
      createFile: (path) =>
          files.where((file) => file.path == path).firstOrNull ??
          outsideOverrides.run(() => File(path)),
    );
  });

  test('Swarm retains the latest 500 messages and their screenshots', () {
    final snapshot = SwarmSnapshot.parse(
      boardJsonl: [
        for (var i = 0; i <= 500; i++)
          jsonEncode({'body': 'Screenshot: $i.png'}),
      ].join('\n'),
    );

    expect(snapshot.messages, hasLength(500));
    expect(snapshot.screenshots, hasLength(500));
    expect(snapshot.screenshots.first.path, '1.png');
    expect(snapshot.screenshots.last.path, '500.png');
  });
}

class _ReviewController extends AgyController {
  _ReviewController(this.activeDiffs) : super(backend: FakeNativeBackend());

  @override
  final List<FileDiffItem> activeDiffs;
}

class _ReviewFile extends Fake implements File {
  _ReviewFile(this.path);

  @override
  final String path;
  final pendingStat = Completer<FileStat>();
  final pendingBytes = Completer<Uint8List>();
  int stats = 0;
  int reads = 0;

  @override
  Future<FileStat> stat() {
    stats++;
    return pendingStat.future;
  }

  @override
  Future<Uint8List> readAsBytes() {
    reads++;
    return pendingBytes.future;
  }

  @override
  Stream<List<int>> openRead([int? start, int? end]) async* {
    reads++;
    yield await pendingBytes.future;
  }
}

class _ImageStat extends Fake implements FileStat {
  _ImageStat(this.type);

  @override
  final FileSystemEntityType type;
  @override
  int get size => 1;
  @override
  DateTime get modified => DateTime.fromMillisecondsSinceEpoch(1);
}

// Keep offsets and newlines so failures can point to the original source.
String _stripNonCode(String source) {
  final masked = source.codeUnits.toList();
  var i = 0;
  void blank([int count = 1]) {
    final end = i + count;
    while (i < end) {
      if (masked[i] != 10 && masked[i] != 13) masked[i] = 32;
      i++;
    }
  }

  bool starts(String value) => source.startsWith(value, i);
  bool isQuote(int at) =>
      source.startsWith("'", at) || source.startsWith('"', at);

  void scanCode({bool interpolation = false}) {
    var braces = 0;
    while (i < source.length) {
      if (starts('//')) {
        while (i < source.length && !starts('\n') && !starts('\r')) {
          blank();
        }
      } else if (starts('/*')) {
        blank(2);
        var depth = 1;
        while (i < source.length && depth > 0) {
          if (starts('/*')) {
            depth++;
            blank(2);
          } else if (starts('*/')) {
            depth--;
            blank(2);
          } else {
            blank();
          }
        }
      } else if (isQuote(i) || (starts('r') && isQuote(i + 1))) {
        final raw = starts('r');
        if (raw) blank();
        final quote = source[i];
        final delimiter = starts(quote * 3) ? quote * 3 : quote;
        blank(delimiter.length);
        while (i < source.length && !starts(delimiter)) {
          if (!raw && starts(r'${')) {
            blank(2);
            scanCode(interpolation: true);
          } else if (!raw && starts(r'\') && i + 1 < source.length) {
            blank(2);
          } else {
            blank();
          }
        }
        if (starts(delimiter)) blank(delimiter.length);
      } else {
        if (interpolation && starts('}')) {
          if (braces == 0) {
            blank();
            return;
          }
          braces--;
        } else if (interpolation && starts('{')) {
          braces++;
        }
        i++;
      }
    }
  }

  scanCode();
  return String.fromCharCodes(masked);
}
