import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../l10n/messages.dart';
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
  String? _lastSentThemeMode;

  final _trayMode = ValueNotifier(false);
  bool _windowFocused = true;

  bool get inTray => _trayMode.value;
  bool get windowFocused => _windowFocused;

  void setWindowFocused(bool focused) {
    _windowFocused = focused;
  }

  static const MethodChannel _trayChannel = MethodChannel('agy_client/tray');
  static TrayLifecycle? _trayOwner;

  ValueListenable<bool> get mode => _trayMode;

  void attach(
    void Function(bool) setInTray, {
    void Function(String)? onOpenWorkspace,
    Future<void> Function()? onQuitRequested,
  }) {
    if (defaultTargetPlatform == TargetPlatform.windows) {
      try {
        _trayChannel.setMethodCallHandler((call) async {
          if (call.method == 'onTrayStateChanged') {
            setInTray(call.arguments == true);
          } else if (call.method == 'onWindowFocusChanged') {
            _windowFocused = call.arguments == true;
          } else if (call.method == 'onOpenWorkspace') {
            final uri = call.arguments is String
                ? (call.arguments as String).trim()
                : '';
            if (uri.isNotEmpty) {
              onOpenWorkspace?.call(uri);
            }
          } else if (call.method == 'onQuitRequested') {
            if (onQuitRequested != null) {
              await onQuitRequested();
            }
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

  Future<void> showNotification({
    required String title,
    required String body,
    bool silent = true,
  }) => _invoke('showNotification', {
    'title': title,
    'body': body,
    'silent': silent,
  });

  Future<void> setMenuLanguage(String language) => _invoke('setMenuLabels', [
    translate(language, 'Open Repultion'),
    translate(language, 'Quit Repultion'),
  ]);

  Future<void> setThemeMode(String mode) async {
    if (_session.disposed) return;
    final normalized = switch (mode.trim().toLowerCase()) {
      'light' => 'light',
      'dark' => 'dark',
      _ => 'system',
    };
    if (_lastSentThemeMode == normalized) return;
    _lastSentThemeMode = normalized;
    await _invoke('setThemeMode', normalized);
  }

  Future<void> _invoke(String method, [Object? arguments]) async {
    if (defaultTargetPlatform != TargetPlatform.windows) return;
    try {
      await _trayChannel.invokeMethod<void>(method, arguments);
    } on MissingPluginException {
      // ignore-silent-catch: Headless tests and non-runner hosts do not register the native tray channel.
    } catch (e) {
      _reportCaught('TRAY', e, null, 'DEBUG');
    }
  }

  void dispose() {
    if (identical(_trayOwner, this)) {
      _trayChannel.setMethodCallHandler(null);
      _trayOwner = null;
    }
    _lastSentThemeMode = null;
    stopHeartbeat();
    _trayMode.dispose();
  }
}
