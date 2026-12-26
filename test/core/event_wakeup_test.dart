import 'dart:async';

import 'package:agy_client/core/agy_controller.dart';
import 'package:agy_client/core/models.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _Controller extends HermeticTestController {
  _Controller(_WakeupBackend backend) : super(backend: backend);

  @override
  Future<void> checkBackendUpdates({bool silent = false}) async {}

  @override
  Future<void> loadGeminiUserSettings() async {}

  @override
  Future<void> refreshWslDistros() async {}
}

class _WakeupBackend extends FakeNativeBackend {
  _WakeupBackend({super.nativeLoaded = false})
    : super(supportsEventWakeup: true);

  Completer<void>? holdBatch;
  int pollCalls = 0;
  int activePolls = 0;
  int peakPolls = 0;
  final heartbeats = <bool>[];

  @override
  List<String> getServerLogs() => const [];

  @override
  Future<List<CoreEvent>> pollEventsAsync() async {
    pollCalls++;
    activePolls++;
    if (activePolls > peakPolls) peakPolls = activePolls;
    final events = pollEvents();
    final hold = holdBatch;
    holdBatch = null;
    try {
      if (hold != null) await hold.future;
      return events;
    } finally {
      activePolls--;
    }
  }

  @override
  void uiHeartbeat(String breadcrumb, {bool paused = false}) {
    heartbeats.add(paused);
  }
}

CoreEvent _log(String line) => CoreEvent(type: 'logLine', raw: {'line': line});

void main() {
  testWidgets('wakeups drain a burst without overlapping polls', (
    tester,
  ) async {
    final backend = _WakeupBackend();
    final controller = _Controller(backend);
    try {
      await controller.initialize();
      await tester.pump(const Duration(seconds: 1));
      expect(backend.pollCalls, 0);

      final hold = backend.holdBatch = Completer<void>();
      backend.enqueueEvents([_log('one'), _log('two')]);
      await tester.pump();
      expect(backend.pollCalls, 1);
      expect(controller.logs, isEmpty);

      backend.enqueueEvents([_log('three')]);
      backend.eventWakeup?.call();
      await tester.pump();
      expect(backend.pollCalls, 1);
      hold.complete();
      await tester.pump();
      await tester.pump(Duration.zero);

      expect(controller.logs, ['one', 'two', 'three']);
      expect(backend.pollCalls, 2);
      expect(backend.peakPolls, 1);
      await tester.pump(const Duration(seconds: 1));
      expect(backend.pollCalls, 2);
    } finally {
      controller.dispose();
    }
  });

  testWidgets('safety polls run at 5 seconds visible and 15 seconds in tray', (
    tester,
  ) async {
    final backend = _WakeupBackend();
    final controller = _Controller(backend);
    try {
      await controller.initialize();
      backend.enqueueEvents([_log('visible')], wakeup: false);
      await tester.pump(const Duration(milliseconds: 4999));
      expect(backend.pollCalls, 0);
      await tester.pump(const Duration(milliseconds: 1));
      expect(controller.logs, ['visible']);

      controller.setInTray(true);
      backend.enqueueEvents([_log('hidden')], wakeup: false);
      await tester.pump(const Duration(milliseconds: 14999));
      expect(backend.pollCalls, 1);
      await tester.pump(const Duration(milliseconds: 1));
      expect(controller.logs, ['visible', 'hidden']);
    } finally {
      controller.dispose();
    }
  });

  testWidgets('tray pauses heartbeats until the window returns', (
    tester,
  ) async {
    final backend = _WakeupBackend(nativeLoaded: true);
    final controller = _Controller(backend);
    try {
      await controller.initialize();
      expect(backend.heartbeats, [false]);

      controller.setInTray(true);
      expect(backend.heartbeats, [false, true]);
      backend.enqueueEvents([
        CoreEvent(
          type: 'serverStatus',
          raw: {
            'status': {'state': 'error'},
          },
        ),
      ]);
      await tester.pump(const Duration(seconds: 4));
      expect(backend.heartbeats, [false, true]);

      controller.setInTray(false);
      expect(backend.heartbeats, [false, true, false]);
      await tester.pump(const Duration(seconds: 1));
      expect(backend.heartbeats, [false, true, false, false]);
    } finally {
      controller.dispose();
    }
  });

  test('an idle terminal keeps fallback polling at 200 ms', () {
    expect(
      AgyController.computePollInterval(
        inTray: false,
        activeIsRunning: false,
        hasPendingRpcs: false,
        isStarting: false,
        loadingConversation: false,
        hasTerminals: true,
      ),
      const Duration(milliseconds: 200),
    );
  });

  testWidgets('dispose unregisters wakeups and cancels a queued drain', (
    tester,
  ) async {
    final backend = _WakeupBackend();
    final controller = _Controller(backend);
    await controller.initialize();
    expect(backend.eventWakeup, isNotNull);
    backend.enqueueEvents([_log('queued')]);
    controller.dispose();

    expect(backend.eventWakeup, isNull);
    await tester.pump();
    expect(backend.pollCalls, 0);
  });
}
