import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:flutter/foundation.dart' show VoidCallback;

class FakeNativeBackend extends MockAgyCoreBackend {
  FakeNativeBackend({
    this.nativeLoaded = true,
    this.alphaState = 'unpatched',
    this.canRestore = false,
    this.serverState = 'stopped',
    this.supportsEventWakeup = false,
    ClientSettings? initialSettings,
  }) : _storedSettings = initialSettings ?? const ClientSettings();

  final bool nativeLoaded;
  String alphaState;
  bool canRestore;
  String serverState;
  @override
  final bool supportsEventWakeup;
  VoidCallback? eventWakeup;
  ClientSettings _storedSettings;
  int startServerCalls = 0;
  int stopServerCalls = 0;
  int stopServerAsyncCalls = 0;
  String? lastStartedBinaryPath;

  @override
  bool get isNativeLoaded => nativeLoaded;

  @override
  bool hasPendingEvents() => !supportsEventWakeup || hasQueuedEvents;

  @override
  void setEventWakeup(VoidCallback? onWakeup) {
    eventWakeup = onWakeup;
    if (hasQueuedEvents) onWakeup?.call();
  }

  @override
  void enqueueEvent(CoreEvent event) {
    final wasEmpty = !hasQueuedEvents;
    super.enqueueEvent(event);
    if (wasEmpty) eventWakeup?.call();
  }

  void enqueueEvents(Iterable<CoreEvent> events, {bool wakeup = true}) {
    final wasEmpty = !hasQueuedEvents;
    for (final event in events) {
      super.enqueueEvent(event);
    }
    if (wakeup && wasEmpty && hasQueuedEvents) eventWakeup?.call();
  }

  @override
  ClientSettings init({String? dataDir}) => _storedSettings;

  @override
  ClientSettings getClientSettings() => _storedSettings;

  @override
  ClientSettings saveClientSettings(ClientSettings settings) {
    _storedSettings = settings;
    return _storedSettings;
  }

  @override
  ServerStatus getServerStatus() => ServerStatus(
        state: serverState,
        port: serverState == 'running' ? 7671 : 0,
        pid: serverState == 'running' ? 4242 : null,
      );

  @override
  ServerStatus stopServer() {
    stopServerCalls++;
    serverState = 'stopped';
    return getServerStatus();
  }

  @override
  ServerStatus stopServerAsync() {
    stopServerAsyncCalls++;
    serverState = 'stopped';
    return getServerStatus();
  }

  @override
  void startServerAsync({
    String? binaryPath,
    String? appDataDir,
    String? profileId,
    bool isolated = false,
  }) {
    startServerCalls++;
    lastStartedBinaryPath = binaryPath;
    serverState = 'running';
  }

  @override
  Map<String, dynamic> getAlphaGateState() => {
        'state': alphaState,
        'canRestore': canRestore,
      };
}
