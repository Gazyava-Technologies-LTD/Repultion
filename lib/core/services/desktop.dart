import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:url_launcher/url_launcher.dart';

import '../agy_ffi.dart';
import '../controllers/settings.dart';
import '../session.dart';

final RegExp _kControlCharRe = RegExp(r'[\x00-\x1f\x7f]');
final RegExp _kSafeWslDistroRe = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]*$');

/// Validates an external [Uri] before launching via `url_launcher` or OS handlers.
bool isSafeExternalUri(Uri uri, {bool allowMailto = false}) {
  final raw = uri.toString();
  if (raw.isEmpty || _kControlCharRe.hasMatch(raw)) {
    return false;
  }
  final scheme = uri.scheme.toLowerCase();
  if (scheme == 'http' || scheme == 'https') {
    return uri.hasAuthority &&
        uri.host.trim().isNotEmpty &&
        !RegExp(r'\s').hasMatch(uri.host);
  }
  if (allowMailto && scheme == 'mailto') {
    return !uri.hasAuthority &&
        uri.path.trim().isNotEmpty &&
        !RegExp(r'\s').hasMatch(uri.path);
  }
  return false;
}

@visibleForTesting
Future<bool> Function(Uri uri)? debugExternalUriLauncher;

Future<bool> launchSafeExternalUri(
  Uri uri, {
  bool allowMailto = false,
  Future<bool> Function(Uri uri)? launcher,
}) async {
  if (!isSafeExternalUri(uri, allowMailto: allowMailto)) {
    return false;
  }
  try {
    final fn = launcher ?? debugExternalUriLauncher;
    if (fn != null) {
      return await fn(uri);
    }
    return await launchUrl(uri, mode: LaunchMode.externalApplication);
  } catch (_) {
    return false;
  }
}

@visibleForTesting
({String executable, List<String> arguments})? buildExternalUrlFallbackCommand(
  Uri uri, {
  bool? isWindows,
  bool? isMacOS,
}) {
  if (!isSafeExternalUri(uri)) return null;
  final normalized = uri.toString();
  final win = isWindows ?? Platform.isWindows;
  final mac = isMacOS ?? Platform.isMacOS;
  if (win) {
    return (
      executable: 'rundll32.exe',
      arguments: ['url.dll,FileProtocolHandler', normalized],
    );
  }
  if (mac) {
    return (executable: 'open', arguments: ['--', normalized]);
  }
  return (executable: 'xdg-open', arguments: [normalized]);
}

({String executable, List<String> arguments})? buildExternalFileOpenCommand(
  String rawPath, {
  bool? isWindows,
  bool? isMacOS,
}) {
  final trimmed = rawPath.trim();
  if (trimmed.isEmpty || _kControlCharRe.hasMatch(trimmed)) {
    return null;
  }
  final win = isWindows ?? Platform.isWindows;
  final mac = isMacOS ?? Platform.isMacOS;
  final pathCtx = win ? p.windows : p.posix;
  final absPath = pathCtx.isAbsolute(trimmed)
      ? pathCtx.normalize(trimmed)
      : pathCtx.normalize(pathCtx.absolute(trimmed));
  if (absPath.isEmpty || absPath.startsWith('-')) {
    return null;
  }
  if (win) {
    return (executable: 'explorer.exe', arguments: [absPath]);
  }
  if (mac) {
    return (executable: 'open', arguments: ['--', absPath]);
  }
  return (executable: 'xdg-open', arguments: [absPath]);
}

({String executable, List<String> arguments})? buildRevealInFileManagerCommand(
  String rawPath, {
  bool isDirectory = false,
  bool? isWindows,
  bool? isMacOS,
}) {
  final trimmed = rawPath.trim();
  if (trimmed.isEmpty || _kControlCharRe.hasMatch(trimmed)) {
    return null;
  }
  final win = isWindows ?? Platform.isWindows;
  final mac = isMacOS ?? Platform.isMacOS;
  final pathCtx = win ? p.windows : p.posix;
  final absPath = pathCtx.isAbsolute(trimmed)
      ? pathCtx.normalize(trimmed)
      : pathCtx.normalize(pathCtx.absolute(trimmed));
  if (absPath.isEmpty || absPath.startsWith('-')) {
    return null;
  }
  if (win) {
    return (
      executable: 'explorer.exe',
      arguments: [if (isDirectory) absPath else '/select,$absPath'],
    );
  }
  if (mac) {
    return (
      executable: 'open',
      arguments: [if (!isDirectory) '-R', '--', absPath],
    );
  }
  return (
    executable: 'xdg-open',
    arguments: [isDirectory ? absPath : pathCtx.dirname(absPath)],
  );
}

@visibleForTesting
bool isSafeWslDistroName(String distro) {
  if (distro.isEmpty || distro.contains('..')) return false;
  return _kSafeWslDistroRe.hasMatch(distro);
}

@visibleForTesting
({String executable, List<String> arguments})? buildWslTerminalCommand(
  String distro, {
  bool useWindowsTerminal = true,
}) {
  if (!isSafeWslDistroName(distro)) return null;
  if (useWindowsTerminal) {
    return (executable: 'wt.exe', arguments: ['wsl.exe', '-d', distro]);
  }
  return (
    executable: 'cmd.exe',
    arguments: ['/c', 'start', '', 'wsl.exe', '-d', distro],
  );
}

typedef ProcessStarter = Future<void> Function(
  String executable,
  List<String> arguments, {
  ProcessStartMode mode,
});

class DesktopService {
  DesktopService({
    required this._backend,
    required this._session,
    required this._notify,
    required this._settings,
    required this._reportCaught,
    required this._reportUserError,
    this._processStarter = Process.start,
  });

  final AgyCoreBackend _backend;
  final ServerSession _session;
  final NotifyChanges _notify;
  final SettingsController _settings;
  final ReportCaught _reportCaught;
  final void Function(String, String, Object, [StackTrace?]) _reportUserError;
  final ProcessStarter _processStarter;
  List<String> _wslDistros = const [];
  String? _inAppNotice;
  Timer? _noticeTimer;
  List<String> get wslDistros => _wslDistros;

  String? get inAppNotice => _inAppNotice;

  Future<Map<String, dynamic>> readClipboardMedia() =>
      _backend.readClipboardMediaAsync();

  void setLastError(String message) {
    _session.lastError = message;
    _notify({}, shellVisible: true);
  }

  void setInAppNotice(String message) {
    _inAppNotice = message;
    _noticeTimer?.cancel();
    _noticeTimer = Timer(const Duration(seconds: 6), () {
      if (!_session.disposed) {
        _inAppNotice = null;
        _notify({}, shellVisible: true);
      }
    });
    _notify({}, shellVisible: true);
  }

  void clearInAppNotice() {
    _noticeTimer?.cancel();
    _inAppNotice = null;
    _notify({}, shellVisible: true);
  }

  void triggerNotification({
    required bool isPermission,
    required String message,
  }) {
    final enabled = isPermission
        ? _session.settings.notifyPermissionPrompt
        : _session.settings.notifyTaskComplete;
    if (!enabled) return;

    if (_session.settings.notifySound ||
        _settings.geminiUserSettings.enableSoundsForSpecialEvents) {
      unawaited(SystemSound.play(SystemSoundType.alert));
    }
    _inAppNotice = message;
    _noticeTimer?.cancel();
    _noticeTimer = Timer(const Duration(seconds: 6), () {
      if (!_session.disposed) {
        _inAppNotice = null;
        _notify({}, shellVisible: true);
      }
    });
    _notify({}, shellVisible: true);
  }

  void triggerTestNotification() {
    if (_session.settings.notifySound ||
        _settings.geminiUserSettings.enableSoundsForSpecialEvents) {
      unawaited(SystemSound.play(SystemSoundType.alert));
    }
    _inAppNotice = 'Notifications are active';
    _noticeTimer?.cancel();
    _noticeTimer = Timer(const Duration(seconds: 4), () {
      if (!_session.disposed) {
        _inAppNotice = null;
        _notify({}, shellVisible: true);
      }
    });
    _notify({}, shellVisible: true);
  }

  Future<void> refreshWslDistros() async {
    if (!Platform.isWindows) return;
    try {
      final res = await Process.run(
        'wsl.exe',
        ['--list', '--quiet'],
        stdoutEncoding: null,
        stderrEncoding: null,
      );
      if (res.exitCode != 0) return;
      final bytes = res.stdout is List<int>
          ? res.stdout as List<int>
          : const <int>[];
      if (bytes.isEmpty) return;
      // wsl.exe outputs UTF-16LE on Windows; decode cleanly by stripping null bytes.
      final decoded = String.fromCharCodes(bytes.where((b) => b != 0));
      final distros = decoded
          .split(RegExp(r'[\r\n]+'))
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .toList();
      _wslDistros = distros;
      _notify({ChangeSlice.settings});
    } catch (e) {
      _reportCaught('WSL', e, null, 'DEBUG');
    }
  }

  Future<void> openWslTerminal(String distro) async {
    if (!Platform.isWindows || distro.isEmpty) return;
    final wtCmd = buildWslTerminalCommand(distro, useWindowsTerminal: true);
    final fallbackCmd = buildWslTerminalCommand(
      distro,
      useWindowsTerminal: false,
    );
    if (wtCmd == null || fallbackCmd == null) {
      _session.lastError = 'Invalid WSL distribution name: $distro';
      _notify({});
      return;
    }
    try {
      await Process.start(wtCmd.executable, wtCmd.arguments);
    } catch (_) {
      try {
        await Process.start(fallbackCmd.executable, fallbackCmd.arguments);
      } catch (e) {
        _session.lastError = 'Could not launch WSL terminal for $distro: $e';
        _notify({});
      }
    }
  }

  Future<void> openWslFiles(String distro) async {
    if (!Platform.isWindows || !isSafeWslDistroName(distro)) return;
    try {
      await Process.start('explorer.exe', ['\\\\wsl.localhost\\$distro']);
    } catch (e) {
      _session.lastError = 'Could not open WSL folder for $distro: $e';
      _notify({});
    }
  }

  Future<void> openSystemNotificationSettings() async {
    try {
      if (Platform.isWindows) {
        await Process.start('explorer.exe', ['ms-settings:notifications']);
      } else if (Platform.isMacOS) {
        await Process.start('open', [
          'x-apple.systempreferences:com.apple.preference.notifications',
        ]);
      } else {
        await Process.start('xdg-open', ['settings://notifications']);
      }
    } catch (e) {
      _reportUserError(
        'NOTIFY_SETTINGS',
        'Could not open notification settings',
        e,
      );
    }
  }

  Future<void> launchExternalUrl(String rawUrl) async {
    if (_session.disposed) return;
    final context = _session.serverContext;
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty || _kControlCharRe.hasMatch(trimmed)) return;
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !isSafeExternalUri(uri)) return;
    if (await launchSafeExternalUri(uri)) return;
    if (_session.disposed || context != _session.serverContext) return;
    if (debugExternalUriLauncher != null) return;
    final fallback = buildExternalUrlFallbackCommand(uri);
    if (fallback == null) return;
    try {
      await Process.start(fallback.executable, fallback.arguments);
    } catch (e) {
      if (_session.disposed || context != _session.serverContext) {
        _reportCaught('OPEN_URL', e);
        return;
      }
      _reportUserError('OPEN_URL', 'Could not open link', e);
    }
  }

  /// Launches a new Repultion window, optionally opening [workspaceUri].
  /// The new window must use another account profile; an account already open
  /// in this window is refused on startup.
  Future<void> openNewWindow({String? workspaceUri}) async {
    try {
      final exe = Platform.resolvedExecutable;
      final args = <String>[
        '--new-window',
        if (workspaceUri != null && workspaceUri.isNotEmpty) ...[
          '--workspace',
          workspaceUri,
        ],
      ];
      await _processStarter(exe, args, mode: ProcessStartMode.detached);
    } catch (e) {
      _session.lastError = 'Failed to open new window: $e';
      _notify({});
    }
  }

  void cancelNotice() {
    _noticeTimer?.cancel();
    _noticeTimer = null;
  }
}
