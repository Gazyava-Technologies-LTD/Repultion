import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../agy_ffi.dart';
import '../session.dart';

/// Keeps the native watchdog in sync with the window's visibility.
class TrayLifecycle {
  TrayLifecycle(this._backend, this._session, this._reportCaught);

  final AgyCoreBackend _backend;
  final ServerSession _session;
  final ReportCaught _reportCaught;
  Timer? _heartbeatTimer;
  bool _heartbeatReady = false;
  String _lastBreadcrumb = 'init';

  final _trayMode = ValueNotifier(false);

  bool get inTray => _trayMode.value;

  static const MethodChannel _trayChannel = MethodChannel('agy_client/tray');
  static TrayLifecycle? _trayOwner;

  ValueListenable<bool> get mode => _trayMode;

  void attach(void Function(bool) setInTray) {
    if (defaultTargetPlatform == TargetPlatform.windows) {
      try {
        _trayChannel.setMethodCallHandler((call) async {
          if (call.method == 'onTrayStateChanged') {
            setInTray(call.arguments == true);
          }
        });
        _trayOwner = this;
      } catch (e) {
        _reportCaught('TRAY', e, null, 'DEBUG');
      }
    }
  }

  void markReady() {
    _heartbeatReady = _backend.isNativeLoaded;
  }

  void recordBatch(int count) {
    _lastBreadcrumb = 'poll_events($count)';
  }

  void setVisibility(bool hidden) {
    _trayMode.value = hidden;
    _lastBreadcrumb = hidden ? 'in_tray' : 'restored_from_tray';
  }

  void recordBreadcrumb(String name) {
    _lastBreadcrumb = name;
    if (_heartbeatReady && !_session.disposed && !inTray) {
      _backend.uiHeartbeat(name);
    }
  }

  void startHeartbeat() {
    stopHeartbeat();
    if (!_heartbeatReady || _session.disposed) return;
    _backend.uiHeartbeat(_lastBreadcrumb, paused: inTray);
    if (inTray) return;
    _heartbeatTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_session.disposed) return;
      _backend.uiHeartbeat(_lastBreadcrumb);
    });
  }

  void stopHeartbeat() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
  }

  Future<void> hideToTray() => _invoke('hideToTray');
  Future<void> quitApp() => _invoke('quitApp');

  Future<void> _invoke(String method) async {
    if (!Platform.isWindows) return;
    try {
      await _trayChannel.invokeMethod<void>(method);
    } catch (e) {
      _reportCaught('TRAY', e, null, 'DEBUG');
    }
  }

  void dispose() {
    if (identical(_trayOwner, this)) {
      _trayChannel.setMethodCallHandler(null);
      _trayOwner = null;
    }
    stopHeartbeat();
    _trayMode.dispose();
  }
}
