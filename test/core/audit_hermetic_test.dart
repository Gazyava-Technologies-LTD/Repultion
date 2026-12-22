import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _RecordingClient implements HttpClient {
  _RecordingClient(this.calls);

  final List<Uri> calls;

  @override
  Duration? connectionTimeout;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    calls.add(url);
    throw const SocketException('network disabled in tests');
  }

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('initialize with native fake backend opens no sockets', () async {
    final calls = <Uri>[];
    final backend = FakeNativeBackend();
    var watchedPaths = 0;
    await HttpOverrides.runZoned(() async {
      final ctrl = createHermeticController(backend: backend);
      ctrl.debugSettingsWatcher = (_) {
        watchedPaths++;
        return const Stream.empty();
      };
      try {
        await ctrl.initialize();
        expect(
          ctrl.effectiveBackendsFolderPath,
          p.join(backend.initializedDataDir!, 'backends'),
        );
        while (ctrl.checkingBackendUpdates) {
          await pumpEventQueue();
        }
      } finally {
        ctrl.dispose();
      }
    }, createHttpClient: (_) => _RecordingClient(calls));
    expect(calls, isEmpty);
    expect(watchedPaths, 0);
    expect(
      p.isWithin(Directory.systemTemp.path, backend.initializedDataDir!),
      isTrue,
    );
  });
}
