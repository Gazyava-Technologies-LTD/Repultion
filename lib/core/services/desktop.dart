import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:url_launcher/url_launcher.dart';

import '../../l10n/messages.dart';
import '../agy_ffi.dart';
import '../controllers/settings.dart';
import '../models/parsing.dart' show fileUriToPath;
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
  final absPath =
      pathCtx.isAbsolute(trimmed) && (!win || !pathCtx.isRootRelative(trimmed))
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
  final win = isWindows ?? Platform.isWindows;
  final mac = isMacOS ?? Platform.isMacOS;
  var trimmed = rawPath.trim();
  if (trimmed.isEmpty || _kControlCharRe.hasMatch(trimmed)) {
    return null;
  }
  if (trimmed.toLowerCase().startsWith('file:')) {
    trimmed = fileUriToPath(trimmed, windows: win).trim();
    if (trimmed.isEmpty || _kControlCharRe.hasMatch(trimmed)) {
      return null;
    }
  }
  final pathCtx = win ? p.windows : p.posix;
  final absPath =
      pathCtx.isAbsolute(trimmed) && (!win || !pathCtx.isRootRelative(trimmed))
      ? pathCtx.normalize(trimmed)
      : pathCtx.normalize(pathCtx.absolute(trimmed));
  if (absPath.isEmpty || absPath.startsWith('-')) {
    return null;
  }
  if (win) {
    return (
      executable: 'explorer.exe',
      // Pass `/select,` as its own argv entry so Dart's Win32 quoting wraps only
      // paths with spaces instead of turning the switch into `"/select,D:\..."`
      // (which Explorer fails to parse and falls back to Documents).
      arguments: isDirectory ? [absPath] : ['/select,', absPath],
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

const MethodChannel _nativeShellChannel = MethodChannel('agy_client/tray');

/// Reveals [rawPath] in the OS file manager. On Windows, uses native
/// `SHOpenFolderAndSelectItems` / `ShellExecuteW` via the runner channel so
/// paths with spaces, commas, `&`, or Unicode never fall back to Documents.
Future<void> revealPathInFileManager(
  String rawPath, {
  bool isDirectory = false,
  ProcessStarter? starter,
}) async {
  final cmd = buildRevealInFileManagerCommand(
    rawPath,
    isDirectory: isDirectory,
  );
  if (cmd == null) return;
  if (starter == null &&
      debugExternalProcessStarter == null &&
      Platform.isWindows) {
    final targetPath = isDirectory ? cmd.arguments.first : cmd.arguments.last;
    try {
      final ok = await _nativeShellChannel.invokeMethod<bool>(
        'revealInFileManager',
        {'path': targetPath, 'isDirectory': isDirectory},
      );
      if (ok == true) return;
    } on MissingPluginException {
      // ignore-silent-catch: fall back to explorer.exe without Windows runner host.
    } on PlatformException {
      // ignore-silent-catch: fall back to explorer.exe on channel errors.
    }
  }
  await startDetachedProcess(cmd.executable, cmd.arguments, starter: starter);
}

@visibleForTesting
bool isSafeWslDistroName(String distro) {
  if (distro.isEmpty || distro.contains('..')) return false;
  return _kSafeWslDistroRe.hasMatch(distro);
}

@visibleForTesting
String decodeWslListOutput(List<int> bytes) {
  if (bytes.length < 2) return '';
  final evenLen = bytes.length & ~1;
  var start = 0;
  if (bytes[0] == 0xFF && bytes[1] == 0xFE) {
    start = 2;
  }
  if (start >= evenLen) return '';
  final codeUnits = Uint16List((evenLen - start) >> 1);
  for (var i = start, j = 0; i < evenLen; i += 2, j++) {
    codeUnits[j] = (bytes[i] & 0xFF) | ((bytes[i + 1] & 0xFF) << 8);
  }
  return String.fromCharCodes(codeUnits);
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

const Set<String> kExecutableFileExtensions = {
  '.exe',
  '.bat',
  '.cmd',
  '.ps1',
  '.lnk',
  '.desktop',
  '.sh',
  '.msi',
  '.com',
  '.scr',
};

/// Returns true when [rawPath] resolves to an executable or script extension
/// that should ask for user confirmation before opening externally.
bool isExecutableFilePath(String rawPath, {bool? isWindows}) {
  final win = isWindows ?? (defaultTargetPlatform == TargetPlatform.windows);
  final trimmed = rawPath.trim();
  if (trimmed.isEmpty) return false;
  final ctx = win ? p.windows : p.posix;
  var base = ctx.basename(trimmed);
  if (win) {
    // Strip any drive-relative prefix (e.g. `C:evil.exe`) before slicing
    // NTFS Alternate Data Streams (e.g. `evil.exe::$DATA`) and trailing
    // dots/spaces that Windows ignores when matching file extensions.
    if (base.length >= 2 && RegExp(r'^[A-Za-z]:').hasMatch(base)) {
      base = base.substring(2);
    }
    final colon = base.indexOf(':');
    if (colon >= 0) {
      base = base.substring(0, colon);
    }
    base = base.replaceFirst(RegExp(r'[. ]+$'), '');
  }
  if (kExecutableFileExtensions.contains(base.toLowerCase())) {
    return true;
  }
  final ext = ctx.extension(base).toLowerCase();
  return kExecutableFileExtensions.contains(ext);
}

typedef ProcessStarter = Future<void> Function(
  String executable,
  List<String> arguments, {
  ProcessStartMode mode,
});

@visibleForTesting
ProcessStarter? debugExternalProcessStarter;

/// Launches an external opener process detached so it does not inherit pipes.
Future<void> startDetachedProcess(
  String executable,
  List<String> arguments, {
  ProcessStarter? starter,
}) {
  final fn = starter ?? debugExternalProcessStarter ?? Process.start;
  return fn(executable, arguments, mode: ProcessStartMode.detached);
}

typedef SystemNotificationSender = Future<void> Function({
  required String title,
  required String body,
  bool silent,
});

class DesktopService {
  DesktopService({
    required this._backend,
    required this._session,
    required this._notify,
    required this._settings,
    required this._reportCaught,
    required this._reportUserError,
    this._processStarter,
    this._readInTray,
    this._readWindowFocused,
    this._showTrayNotification,
  });

  final AgyCoreBackend _backend;
  final ServerSession _session;
  final NotifyChanges _notify;
  final SettingsController _settings;
  final ReportCaught _reportCaught;
  final void Function(String, String, Object, [StackTrace?]) _reportUserError;
  final ProcessStarter? _processStarter;
  final bool Function()? _readInTray;
  final bool Function()? _readWindowFocused;
  final SystemNotificationSender? _showTrayNotification;
  List<String> _wslDistros = const [];
  String? _inAppNotice;
  Timer? _noticeTimer;
  List<String> get wslDistros => _wslDistros;

  String? get inAppNotice => _inAppNotice;

  Future<void> _startDetached(String executable, List<String> arguments) =>
      startDetachedProcess(executable, arguments, starter: _processStarter);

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

  void _playSound({required bool isPermission}) {
    if (!_session.settings.notifySound &&
        !_settings.geminiUserSettings.enableSoundsForSpecialEvents) {
      return;
    }
    final volume = (_settings.geminiUserSettings.agentSoundVolume / 100.0)
        .clamp(0.0, 1.0);
    if (volume <= 0.0) return;
    final kind = isPermission ? 'actionRequired' : 'cascadeDone';
    unawaited(() async {
      final outcome = await _backend.playNotificationSoundAsync(
        kind,
        volume: volume,
      );
      if (!_session.disposed && outcome == SoundPlaybackResult.failed) {
        await SystemSound.play(SystemSoundType.alert);
      }
    }());
  }

  void triggerNotification({
    required bool isPermission,
    String? title,
    List<Object> titleArgs = const [],
    required String message,
    List<Object> messageArgs = const [],
    bool isConversationInView = false,
  }) {
    final enabled = isPermission
        ? _session.settings.notifyPermissionPrompt
        : _session.settings.notifyTaskComplete;
    if (!enabled) return;

    final inBackground =
        _readInTray?.call() == true || _readWindowFocused?.call() == false;
    final shouldAlert = isPermission || inBackground || !isConversationInView;
    if (!shouldAlert) return;

    _playSound(isPermission: isPermission);

    final language = _session.settings.uiLanguage;
    final localizedBody = messageArgs.isEmpty
        ? translate(language, message)
        : translate(language, message, messageArgs);
    if (!_session.disposed && (inBackground || !isConversationInView)) {
      final resolvedTitle = title != null && title.isNotEmpty
          ? (title == 'Repultion'
                ? 'Repultion'
                : (titleArgs.isEmpty
                      ? translate(language, title)
                      : translate(language, title, titleArgs)))
          : (isPermission
                ? translate(language, 'Repultion — Confirmation needed')
                : 'Repultion');
      unawaited(
        _sendSystemNotification(
          title: resolvedTitle,
          body: localizedBody,
          silent: true,
        ),
      );
    }
    // Match original Antigravity: do not show an intrusive top in-app banner
    // whenever an agent finishes responding while the user is already viewing
    // the window. Only surface in-app floating toasts for permission prompts.
    if (!isPermission) return;
    _inAppNotice = localizedBody;
    _noticeTimer?.cancel();
    _noticeTimer = Timer(const Duration(seconds: 6), () {
      if (!_session.disposed) {
        _inAppNotice = null;
        _notify({}, shellVisible: true);
      }
    });
    _notify({}, shellVisible: true);
  }

  Future<void> _sendSystemNotification({
    required String title,
    required String body,
    bool silent = true,
  }) async {
    try {
      if (defaultTargetPlatform == TargetPlatform.windows) {
        final sender = _showTrayNotification;
        if (sender != null) {
          await sender(title: title, body: body, silent: silent);
        }
      } else if (defaultTargetPlatform == TargetPlatform.linux) {
        await _startDetached('notify-send', [
          '--app-name=Repultion',
          if (silent) ...['-h', 'boolean:suppress-sound:true'],
          '--',
          title,
          body,
        ]);
      } else if (defaultTargetPlatform == TargetPlatform.macOS) {
        final escapedTitle = title.replaceAll('\\', '\\\\').replaceAll('"', '\\"');
        final escapedBody = body.replaceAll('\\', '\\\\').replaceAll('"', '\\"');
        await _startDetached('osascript', [
          '-e',
          'display notification "$escapedBody" with title "$escapedTitle"',
        ]);
      }
    } on ProcessException catch (e) {
      _reportCaught('NOTIFY_SEND', e, null, 'DEBUG');
    } catch (e, st) {
      _reportCaught('SYSTEM_NOTIFY', e, st, 'DEBUG');
    }
  }

  void triggerTestNotification() {
    _playSound(isPermission: false);
    unawaited(
      _sendSystemNotification(
        title: 'Repultion',
        body: translate(_session.settings.uiLanguage, 'Notifications are active'),
        silent: true,
      ),
    );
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
    if (defaultTargetPlatform != TargetPlatform.windows) return;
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
      final decoded = decodeWslListOutput(bytes);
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
    if (defaultTargetPlatform != TargetPlatform.windows || distro.isEmpty) {
      return;
    }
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
      await _startDetached(wtCmd.executable, wtCmd.arguments);
    } catch (wtError) {
      _reportCaught('WSL_TERMINAL', wtError, null, 'DEBUG');
      try {
        await _startDetached(fallbackCmd.executable, fallbackCmd.arguments);
      } catch (e) {
        _session.lastError = 'Could not launch WSL terminal for $distro: $e';
        _notify({});
      }
    }
  }

  Future<void> openWslFiles(String distro) async {
    if (defaultTargetPlatform != TargetPlatform.windows ||
        !isSafeWslDistroName(distro)) {
      return;
    }
    try {
      await _startDetached('explorer.exe', ['\\\\wsl.localhost\\$distro']);
    } catch (e) {
      _session.lastError = 'Could not open WSL folder for $distro: $e';
      _notify({});
    }
  }

  Future<void> openSystemNotificationSettings() async {
    if (defaultTargetPlatform == TargetPlatform.linux) {
      // settings://notifications is not a valid URI scheme on Linux desktop.
      return;
    }
    try {
      if (defaultTargetPlatform == TargetPlatform.windows) {
        await _startDetached('explorer.exe', ['ms-settings:notifications']);
      } else if (defaultTargetPlatform == TargetPlatform.macOS) {
        await _startDetached('open', [
          'x-apple.systempreferences:com.apple.preference.notifications',
        ]);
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
    final fallback = buildExternalUrlFallbackCommand(
      uri,
      isWindows: defaultTargetPlatform == TargetPlatform.windows,
      isMacOS: defaultTargetPlatform == TargetPlatform.macOS,
    );
    if (fallback == null) return;
    try {
      await _startDetached(fallback.executable, fallback.arguments);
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
      await _startDetached(exe, args);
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
