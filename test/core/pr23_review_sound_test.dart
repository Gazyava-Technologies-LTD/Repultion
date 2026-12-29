import 'package:agy_client/core/agy_ffi.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _SoundOutcomeBackend extends FakeNativeBackend {
  _SoundOutcomeBackend() : super(nativeLoaded: false, serverState: 'running');

  final List<({String kind, double volume})> calls = [];
  SoundPlaybackResult Function(String kind, double volume)? handler;

  @override
  Future<SoundPlaybackResult> playNotificationSoundAsync(
    String kind, {
    double volume = 1.0,
  }) async {
    calls.add((kind: kind, volume: volume));
    return handler?.call(kind, volume) ?? SoundPlaybackResult.played;
  }
}

class _SoundTestController extends HermeticTestController {
  _SoundTestController(AgyCoreBackend backend) : super(backend: backend);

  void setSoundVolume(int percent) {
    settingsController.geminiUserSettings = settingsController
        .geminiUserSettings
        .copyWith(agentSoundVolume: percent);
    notifyListeners();
  }

  void fireNotification({bool isPermission = false}) {
    desktopService.triggerNotification(
      isPermission: isPermission,
      message: 'Done',
      isConversationInView: false,
    );
  }

  @override
  Future<void> refreshConversations() async {}
  @override
  Future<void> refreshServerSettings() async {}
  @override
  Future<void> refreshAuthAndProfile() async {}
  @override
  Future<void> refreshModels() async {}
  @override
  Future<void> refreshWorkspaces() async {}
  @override
  Future<void> refreshMcpServers() async {}
  @override
  Future<void> refreshCustomizations() async {}
  @override
  Future<void> refreshPlugins() async {}
  @override
  Future<void> refreshTerminals() async {}
  @override
  Future<void> refreshTriggersAndSidecars() async {}
  @override
  Future<void> refreshRemotes() async {}
  @override
  Future<void> refreshPluginUpdates() async {}
  @override
  Future<void> checkBackendUpdates({bool silent = false}) async {}
  @override
  Future<void> refreshActiveDiffs() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('PR #23 review — Notification sound outcomes (item 31)', () {
    test(
      'cooldown suppression triggers zero fallback beeps, failure triggers exactly one fallback beep, and 0% volume triggers neither',
      () async {
        var systemBeepCount = 0;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, (call) async {
              if (call.method == 'SystemSound.play') {
                systemBeepCount++;
              }
              return null;
            });
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(SystemChannels.platform, null);
        });

        final backend = _SoundOutcomeBackend();
        final ctrl = _SoundTestController(backend);
        addTearDown(ctrl.dispose);

        ctrl.updateClientSettings(
          ctrl.settings.copyWith(
            notifySound: true,
            notifyTaskComplete: true,
            notifyPermissionPrompt: true,
          ),
        );
        ctrl.setSoundVolume(25);

        // Two events back-to-back: 1st plays, 2nd is suppressed by 2s cooldown -> ZERO system beeps.
        var eventIndex = 0;
        backend.handler = (kind, volume) {
          eventIndex++;
          return eventIndex == 1
              ? SoundPlaybackResult.played
              : SoundPlaybackResult.suppressed;
        };
        ctrl.fireNotification();
        ctrl.fireNotification();
        await Future<void>.delayed(Duration.zero);
        expect(backend.calls.length, 2);
        expect(backend.calls[0].volume, closeTo(0.25, 1e-6));
        expect(systemBeepCount, 0);

        // Missing file / missing player -> SoundPlaybackResult.failed -> ONE fallback system beep.
        backend.calls.clear();
        backend.handler = (kind, volume) => SoundPlaybackResult.failed;
        ctrl.fireNotification(isPermission: true);
        await Future<void>.delayed(Duration.zero);
        expect(backend.calls.length, 1);
        expect(backend.calls.single.kind, 'actionRequired');
        expect(systemBeepCount, 1);

        // 0% volume -> neither backend call nor fallback beep.
        backend.calls.clear();
        ctrl.setSoundVolume(0);
        ctrl.fireNotification();
        await Future<void>.delayed(Duration.zero);
        expect(backend.calls, isEmpty);
        expect(systemBeepCount, 1);
      },
    );
  });
}
