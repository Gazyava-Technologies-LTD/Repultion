import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart'
    show VoidCallback, protected, visibleForTesting;
import 'package:path/path.dart' as p;

import 'diag_reporter.dart';
import 'models.dart';

const String kLanguageServerService = 'exa.language_server_pb.LanguageServerService';
const String kConversationService = 'jetski.product.v1.ConversationService';
const String kCascadePluginsService = 'exa.cascade_plugins_pb.CascadePluginsService';

/// Outcome of playing a notification sound via the native backend.
enum SoundPlaybackResult {
  /// Sound file was resolved and playback succeeded.
  played,
  /// Playback was intentionally suppressed (0% volume or cooldown window).
  suppressed,
  /// Playback failed (missing file, invalid kind, or no working audio player).
  failed,
}

abstract class AgyCoreBackend {
  bool get isNativeLoaded;
  String? get loadError;

  ClientSettings init({String? dataDir});
  String? discoverBinary();
  void startServerAsync({
    String? binaryPath,
    String? appDataDir,
    String? profileId,
    bool isolated = false,
  });
  ServerStatus stopServerAsync();
  ServerStatus getServerStatus();
  List<String> getServerLogs();
  ClientSettings getClientSettings();
  ClientSettings saveClientSettings(ClientSettings settings);
  ClientSettings saveClientSettingsChanges(ClientSettings previous, ClientSettings next);
  void rpcAsync(String requestId, String service, String method, Map<String, dynamic> body);
  bool cancelRpc(String requestId) => false;
  void startStream(String streamId, String service, String method, Map<String, dynamic> body);
  void stopStream(String streamId);
  List<CoreEvent> pollEvents();
  Future<List<CoreEvent>> pollEventsAsync();
  bool get supportsEventWakeup => false;
  bool hasPendingEvents() => true;
  void setEventWakeup(VoidCallback? onWakeup) {}
  Map<String, dynamic> readClipboardMedia();
  Future<Map<String, dynamic>> readClipboardMediaAsync() =>
      Future<Map<String, dynamic>>.sync(readClipboardMedia);
  Map<String, dynamic> getAlphaGateState();
  void logDiag(String level, String tag, String message);
  void uiHeartbeat(String breadcrumb, {bool paused = false});
  String? getLogFilePath();
  ServerStatus poolStartWorkerAsync({
    required String profileId,
    String? binaryPath,
    String? appDataDir,
    bool isolated = true,
  });
  ServerStatus poolStartProbeWorkerAsync({
    required String profileId,
    String? binaryPath,
    String? appDataDir,
    bool isolated = true,
  }) =>
      poolStartWorkerAsync(
        profileId: profileId,
        binaryPath: binaryPath,
        appDataDir: appDataDir,
        isolated: isolated,
      );
  ServerStatus poolStopWorker(String profileId);
  void poolStopAll();
  Map<String, ServerStatus> poolStatuses();
  void poolRpcAsync(
    String requestId,
    String profileId,
    String service,
    String method,
    Map<String, dynamic> body,
  );
  void poolStartStream(
    String streamId,
    String profileId,
    String service,
    String method,
    Map<String, dynamic> body,
  );
  bool get supportsVoiceInput => false;
  VoiceStatus getVoiceStatus() => const VoiceStatus();
  Future<VoiceStatus> getVoiceStatusAsync() =>
      Future<VoiceStatus>.sync(getVoiceStatus);
  VoiceState startVoiceRecording({String targetKey = 'main'}) =>
      throw StateError('Voice input is not supported by this native library.');
  Future<VoiceState> startVoiceRecordingAsync({String targetKey = 'main'}) =>
      Future<VoiceState>.sync(
        () => startVoiceRecording(targetKey: targetKey),
      );
  VoiceState stopVoiceRecording() => const VoiceState();
  VoiceState cancelVoiceInput() => const VoiceState();
  VoiceState installLocalVoice({String? modelId}) =>
      throw StateError('Voice input is not supported by this native library.');
  bool deleteLocalVoiceModel(String modelId) => false;
  Future<bool> deleteLocalVoiceModelAsync(String modelId) =>
      Future<bool>.sync(() => deleteLocalVoiceModel(modelId));
  bool get supportsVoiceMode => false;
  VoiceModeState getVoiceModeStatus() => const VoiceModeState();
  VoiceModeState startVoiceMode({
    required String cascadeId,
    String? voiceName,
    double? playbackSpeed,
    int? planModel,
    String? language,
  }) => throw StateError('Voice mode is not supported by this native library.');
  Future<VoiceModeState> startVoiceModeAsync({
    required String cascadeId,
    String? voiceName,
    double? playbackSpeed,
    int? planModel,
    String? language,
  }) => Future<VoiceModeState>.sync(
    () => startVoiceMode(
      cascadeId: cascadeId,
      voiceName: voiceName,
      playbackSpeed: playbackSpeed,
      planModel: planModel,
      language: language,
    ),
  );
  VoiceModeState stopVoiceMode() => const VoiceModeState();
  VoiceModeState setVoiceModeMuted(bool muted) => const VoiceModeState();
  VoiceModeState setVoiceModeSpeed(double speed) => const VoiceModeState();
  bool playNotificationSound(String kind, {double volume = 1.0}) => false;

  /// Non-blocking notification sound playback returning the actual outcome so
  /// callers trigger a system fallback alert only on [SoundPlaybackResult.failed],
  /// never on [SoundPlaybackResult.suppressed].
  Future<SoundPlaybackResult> playNotificationSoundAsync(
    String kind, {
    double volume = 1.0,
  }) async => playNotificationSound(kind, volume: volume)
      ? SoundPlaybackResult.played
      : SoundPlaybackResult.failed;

  bool removeProfileDir(String profileId) => false;
  void shutdown();
}

typedef _FreeStrNative = Void Function(Pointer<Utf8>);
typedef _FreeStrDart = void Function(Pointer<Utf8>);

typedef _PlaySoundNative = Pointer<Utf8> Function(Pointer<Utf8>, Double);
typedef _PlaySoundDart = Pointer<Utf8> Function(Pointer<Utf8>, double);

typedef _NoArgNative = Pointer<Utf8> Function();
typedef _NoArgDart = Pointer<Utf8> Function();

typedef _WakeupCallback = Void Function();
typedef _SetWakeupNative = Void Function(
  Pointer<NativeFunction<_WakeupCallback>>,
);
typedef _SetWakeupDart = void Function(
  Pointer<NativeFunction<_WakeupCallback>>,
);

typedef _Str1Native = Pointer<Utf8> Function(Pointer<Utf8>);
typedef _Str1Dart = Pointer<Utf8> Function(Pointer<Utf8>);

typedef _Str4Native = Pointer<Utf8> Function(
  Pointer<Utf8>,
  Pointer<Utf8>,
  Pointer<Utf8>,
  Pointer<Utf8>,
);
typedef _Str4Dart = Pointer<Utf8> Function(
  Pointer<Utf8>,
  Pointer<Utf8>,
  Pointer<Utf8>,
  Pointer<Utf8>,
);

class AgyCoreFfi extends AgyCoreBackend {
  AgyCoreFfi._(this._lib) {
    _freeStr = _lib.lookupFunction<_FreeStrNative, _FreeStrDart>('agy_core_free_string');
    _init = _lib.lookupFunction<_Str1Native, _Str1Dart>('agy_core_init');
    _discoverBinary = _lib.lookupFunction<_NoArgNative, _NoArgDart>('agy_core_discover_binary');
    _startServerAsync = _lib.lookupFunction<_Str1Native, _Str1Dart>('agy_core_start_server_async');
    _stopServerAsync = _lib.lookupFunction<_NoArgNative, _NoArgDart>(
      'agy_core_stop_server_async',
    );
    _serverStatus = _lib.lookupFunction<_NoArgNative, _NoArgDart>('agy_core_server_status');
    _serverLogs = _lib.lookupFunction<_NoArgNative, _NoArgDart>('agy_core_server_logs');
    _getSettings = _lib.lookupFunction<_NoArgNative, _NoArgDart>('agy_core_get_client_settings');
    _saveSettings = _lib.lookupFunction<_Str1Native, _Str1Dart>('agy_core_save_client_settings');
    _saveSettingsChanges = _lib.lookupFunction<_Str1Native, _Str1Dart>(
      'agy_core_save_client_settings_changes',
    );
    _rpcAsync = _lib.lookupFunction<_Str4Native, _Str4Dart>('agy_core_rpc_async');
    if (_lib.providesSymbol('agy_core_cancel_rpc')) {
      _cancelRpc = _lib.lookupFunction<_Str1Native, _Str1Dart>('agy_core_cancel_rpc');
    }
    _streamStart = _lib.lookupFunction<_Str4Native, _Str4Dart>('agy_core_stream_start');
    _streamStop = _lib.lookupFunction<_Str1Native, _Str1Dart>('agy_core_stream_stop');
    _pollEvents = _lib.lookupFunction<_NoArgNative, _NoArgDart>('agy_core_poll_events');
    if (_lib.providesSymbol('agy_core_has_pending_events') &&
        _lib.providesSymbol('agy_core_set_event_wakeup')) {
      _hasPendingEvents = _lib.lookupFunction<Uint8 Function(), int Function()>(
        'agy_core_has_pending_events',
        isLeaf: true,
      );
      _setEventWakeup = _lib.lookupFunction<_SetWakeupNative, _SetWakeupDart>(
        'agy_core_set_event_wakeup',
      );
    }
    _readClipboardMedia =
        _lib.lookupFunction<_NoArgNative, _NoArgDart>('agy_core_read_clipboard_media');
    _getAlphaGateState =
        _lib.lookupFunction<_NoArgNative, _NoArgDart>('agy_core_get_alpha_gate_state');
    _logLine = _lib.lookupFunction<_Str1Native, _Str1Dart>('agy_core_log_line');
    _uiHeartbeat = _lib.lookupFunction<_Str1Native, _Str1Dart>('agy_core_ui_heartbeat');
    _logPath = _lib.lookupFunction<_NoArgNative, _NoArgDart>('agy_core_log_path');
    _poolStartWorkerAsync = _lib.lookupFunction<_Str1Native, _Str1Dart>(
      'agy_core_pool_start_worker_async',
    );
    _poolStopWorker = _lib.lookupFunction<_Str1Native, _Str1Dart>(
      'agy_core_pool_stop_worker',
    );
    _poolStopAll = _lib.lookupFunction<_NoArgNative, _NoArgDart>(
      'agy_core_pool_stop_all',
    );
    _poolStatuses = _lib.lookupFunction<_NoArgNative, _NoArgDart>(
      'agy_core_pool_statuses',
    );
    _poolRpcAsync = _lib.lookupFunction<_Str1Native, _Str1Dart>(
      'agy_core_pool_rpc_async',
    );
    _poolStreamStart = _lib.lookupFunction<_Str1Native, _Str1Dart>(
      'agy_core_pool_stream_start',
    );
    _shutdown = _lib.lookupFunction<_NoArgNative, _NoArgDart>('agy_core_shutdown');
    if (_lib.providesSymbol('agy_core_voice_status') &&
        _lib.providesSymbol('agy_core_voice_start') &&
        _lib.providesSymbol('agy_core_voice_stop') &&
        _lib.providesSymbol('agy_core_voice_cancel') &&
        _lib.providesSymbol('agy_core_voice_install_local') &&
        _lib.providesSymbol('agy_core_voice_delete_model')) {
      _voiceStatus =
          _lib.lookupFunction<_NoArgNative, _NoArgDart>('agy_core_voice_status');
      _voiceStart =
          _lib.lookupFunction<_Str1Native, _Str1Dart>('agy_core_voice_start');
      _voiceStop =
          _lib.lookupFunction<_NoArgNative, _NoArgDart>('agy_core_voice_stop');
      _voiceCancel =
          _lib.lookupFunction<_NoArgNative, _NoArgDart>('agy_core_voice_cancel');
      _voiceInstallLocal = _lib.lookupFunction<_Str1Native, _Str1Dart>(
        'agy_core_voice_install_local',
      );
      _voiceDeleteModel = _lib.lookupFunction<_Str1Native, _Str1Dart>(
        'agy_core_voice_delete_model',
      );
    }
    if (_lib.providesSymbol('agy_core_voice_mode_status') &&
        _lib.providesSymbol('agy_core_voice_mode_start') &&
        _lib.providesSymbol('agy_core_voice_mode_stop') &&
        _lib.providesSymbol('agy_core_voice_mode_set_muted') &&
        _lib.providesSymbol('agy_core_voice_mode_set_speed')) {
      _voiceModeStatus = _lib.lookupFunction<_NoArgNative, _NoArgDart>(
        'agy_core_voice_mode_status',
      );
      _voiceModeStart = _lib.lookupFunction<_Str1Native, _Str1Dart>(
        'agy_core_voice_mode_start',
      );
      _voiceModeStop = _lib.lookupFunction<_NoArgNative, _NoArgDart>(
        'agy_core_voice_mode_stop',
      );
      _voiceModeSetMuted = _lib.lookupFunction<_Str1Native, _Str1Dart>(
        'agy_core_voice_mode_set_muted',
      );
      _voiceModeSetSpeed = _lib.lookupFunction<_Str1Native, _Str1Dart>(
        'agy_core_voice_mode_set_speed',
      );
    }
    if (_lib.providesSymbol('agy_core_play_notification_sound')) {
      _playNotificationSound =
          _lib.lookupFunction<_PlaySoundNative, _PlaySoundDart>(
        'agy_core_play_notification_sound',
      );
    }
    if (_lib.providesSymbol('agy_core_remove_profile_dir')) {
      _removeProfileDir = _lib.lookupFunction<_Str1Native, _Str1Dart>(
        'agy_core_remove_profile_dir',
      );
    }
  }

  final DynamicLibrary _lib;
  late final _FreeStrDart _freeStr;
  late final _Str1Dart _init;
  late final _NoArgDart _discoverBinary;
  late final _Str1Dart _startServerAsync;
  late final _NoArgDart _stopServerAsync;
  late final _NoArgDart _serverStatus;
  late final _NoArgDart _serverLogs;
  late final _NoArgDart _getSettings;
  late final _Str1Dart _saveSettings;
  late final _Str1Dart _saveSettingsChanges;
  late final _Str4Dart _rpcAsync;
  _Str1Dart? _cancelRpc;
  late final _Str4Dart _streamStart;
  late final _Str1Dart _streamStop;
  late final _NoArgDart _pollEvents;
  int Function()? _hasPendingEvents;
  _SetWakeupDart? _setEventWakeup;
  NativeCallable<_WakeupCallback>? _eventWakeup;
  late final _NoArgDart _readClipboardMedia;
  late final _NoArgDart _getAlphaGateState;
  late final _Str1Dart _logLine;
  late final _Str1Dart _uiHeartbeat;
  late final _NoArgDart _logPath;
  late final _Str1Dart _poolStartWorkerAsync;
  late final _Str1Dart _poolStopWorker;
  late final _NoArgDart _poolStopAll;
  late final _NoArgDart _poolStatuses;
  late final _Str1Dart _poolRpcAsync;
  late final _Str1Dart _poolStreamStart;
  _NoArgDart? _voiceStatus;
  _Str1Dart? _voiceStart;
  _NoArgDart? _voiceStop;
  _NoArgDart? _voiceCancel;
  _Str1Dart? _voiceInstallLocal;
  _Str1Dart? _voiceDeleteModel;
  _NoArgDart? _voiceModeStatus;
  _Str1Dart? _voiceModeStart;
  _NoArgDart? _voiceModeStop;
  _Str1Dart? _voiceModeSetMuted;
  _Str1Dart? _voiceModeSetSpeed;
  _PlaySoundDart? _playNotificationSound;
  _Str1Dart? _removeProfileDir;
  late final _NoArgDart _shutdown;

  @override
  bool get isNativeLoaded => true;

  @override
  String? get loadError => null;

  static Future<T> _runInIsolate<T>(T Function(AgyCoreFfi ffi) action) =>
      Isolate.run(() {
        final backend = loadOrMock();
        if (backend is! AgyCoreFfi) {
          throw StateError(backend.loadError ?? 'Native core unavailable');
        }
        return action(backend);
      });

  static AgyCoreBackend loadOrMock() {
    final fileName = switch (Platform.operatingSystem) {
      'windows' => 'agy_core.dll',
      'macos' => 'libagy_core.dylib',
      _ => 'libagy_core.so',
    };
    final candidates = libraryCandidates(
      exeDir: p.dirname(Platform.resolvedExecutable),
      cwd: Directory.current.path,
      fileName: fileName,
      isReleaseMode: const bool.fromEnvironment('dart.vm.product'),
    );
    final errors = <String>[];
    for (final candidate in candidates) {
      if (!File(candidate).existsSync() && candidate.contains(Platform.pathSeparator)) {
        continue;
      }
      try {
        final lib = DynamicLibrary.open(candidate);
        return AgyCoreFfi._(lib);
      } catch (e) {
        errors.add('$candidate: $e');
      }
    }
    return MockAgyCoreBackend(
      loadError: errors.isEmpty
          ? 'agy_core native library not found'
          : errors.join('\n'),
    );
  }

  @visibleForTesting
  static List<String> libraryCandidates({
    required String exeDir,
    required String cwd,
    required String fileName,
    required bool isReleaseMode,
  }) => [
    p.join(exeDir, fileName),
    p.join(exeDir, 'lib', fileName),
    if (!isReleaseMode) ...[
      p.join(cwd, 'rust', 'target', 'release', fileName),
      p.join(cwd, 'rust', 'target', 'debug', fileName),
      fileName,
    ],
  ];

  dynamic _consume(Pointer<Utf8> ptr) {
    try {
      return _decodeResponse(ptr.toDartString());
    } finally {
      _freeStr(ptr);
    }
  }

  static dynamic _decodeResponse(String raw) {
    final decoded = jsonDecode(raw) as Map<String, dynamic>;
    if (decoded['ok'] != true) {
      throw StateError(decoded['error']?.toString() ?? 'Unknown native error');
    }
    return decoded['data'];
  }

  dynamic _call1(_Str1Dart fn, String arg) {
    final p1 = arg.toNativeUtf8();
    try {
      return _consume(fn(p1));
    } finally {
      malloc.free(p1);
    }
  }

  dynamic _call4(_Str4Dart fn, String a, String b, String c, String d) {
    final pa = a.toNativeUtf8();
    final pb = b.toNativeUtf8();
    final pc = c.toNativeUtf8();
    final pd = d.toNativeUtf8();
    try {
      return _consume(fn(pa, pb, pc, pd));
    } finally {
      malloc.free(pa);
      malloc.free(pb);
      malloc.free(pc);
      malloc.free(pd);
    }
  }

  @override
  ClientSettings init({String? dataDir}) {
    final data = _call1(_init, jsonEncode({'dataDir': dataDir}));
    return ClientSettings.fromJson((data as Map<String, dynamic>?) ?? const {});
  }

  @override
  String? discoverBinary() {
    final data = _consume(_discoverBinary());
    return data is String && data.isNotEmpty ? data : null;
  }

  @override
  void startServerAsync({
    String? binaryPath,
    String? appDataDir,
    String? profileId,
    bool isolated = false,
  }) {
    _call1(
      _startServerAsync,
      jsonEncode({
        'binaryPath': ?binaryPath,
        'appDataDir': ?appDataDir,
        'profileId': ?profileId,
        'isolated': isolated,
      }),
    );
  }

  @override
  ServerStatus stopServerAsync() {
    final data = _consume(_stopServerAsync());
    return ServerStatus.fromJson((data as Map<String, dynamic>?) ?? const {});
  }

  @override
  ServerStatus getServerStatus() {
    final data = _consume(_serverStatus());
    return ServerStatus.fromJson((data as Map<String, dynamic>?) ?? const {});
  }

  @override
  List<String> getServerLogs() {
    final data = _consume(_serverLogs());
    return (data as List<dynamic>? ?? const []).map((e) => e.toString()).toList();
  }

  @override
  ClientSettings getClientSettings() {
    final data = _consume(_getSettings());
    return ClientSettings.fromJson((data as Map<String, dynamic>?) ?? const {});
  }

  @override
  ClientSettings saveClientSettings(ClientSettings settings) {
    final data = _call1(_saveSettings, jsonEncode(settings.toJson()));
    return ClientSettings.fromJson((data as Map<String, dynamic>?) ?? const {});
  }

  @override
  ClientSettings saveClientSettingsChanges(ClientSettings previous, ClientSettings next) {
    final data = _call1(_saveSettingsChanges, jsonEncode({
      'before': previous.toJson(),
      'after': next.toJson(),
    }));
    return ClientSettings.fromJson(data as Map<String, dynamic>);
  }

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    _call4(_rpcAsync, requestId, service, method, jsonEncode(body));
  }

  @override
  bool cancelRpc(String requestId) {
    final cancel = _cancelRpc;
    return cancel != null && _call1(cancel, requestId) == true;
  }

  @override
  void startStream(
    String streamId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    _call4(_streamStart, streamId, service, method, jsonEncode(body));
  }

  @override
  void stopStream(String streamId) {
    _call1(_streamStop, streamId);
  }

  @override
  List<CoreEvent> pollEvents() => _decodeEvents(_consume(_pollEvents()));

  @override
  Future<List<CoreEvent>> pollEventsAsync() {
    if (!hasPendingEvents()) return Future.value(const []);
    final ptr = _pollEvents();
    final String raw;
    final int byteLength;
    try {
      byteLength = ptr.length;
      raw = ptr.toDartString(length: byteLength);
    } finally {
      _freeStr(ptr);
    }
    return decodePollEventsAsync(raw, byteLength: byteLength);
  }

  @override
  bool get supportsEventWakeup => _setEventWakeup != null;

  @override
  bool hasPendingEvents() => (_hasPendingEvents?.call() ?? 1) != 0;

  @override
  void setEventWakeup(VoidCallback? onWakeup) {
    final setWakeup = _setEventWakeup;
    if (setWakeup == null) return;
    // Rust waits for in-flight invocations before the old callable is closed.
    setWakeup(nullptr);
    _eventWakeup?.close();
    _eventWakeup = null;
    if (onWakeup != null) {
      final callable = NativeCallable<_WakeupCallback>.listener(onWakeup);
      _eventWakeup = callable;
      setWakeup(callable.nativeFunction);
    }
  }

  /// UTF-8 byte threshold above which `pollEventsAsync` moves JSON decoding
  /// off the UI isolate so large trajectories and diffs do not drop frames.
  static const int pollEventsIsolateThresholdBytes = 48 * 1024;

  static _FfiEventDecodeWorker? _decodeWorker;
  static Future<_FfiEventDecodeWorker>? _decodeWorkerSpawning;

  static Future<_FfiEventDecodeWorker> _acquireDecodeWorker() {
    final existing = _decodeWorker;
    if (existing != null && !existing.isClosed) {
      return Future.value(existing);
    }
    return _decodeWorkerSpawning ??= _FfiEventDecodeWorker.spawn().then((w) {
      _decodeWorker = w;
      _decodeWorkerSpawning = null;
      return w;
    }, onError: (Object err, StackTrace st) {
      _decodeWorkerSpawning = null;
      Error.throwWithStackTrace(err, st);
    });
  }

  /// Disposes the shared background JSON decode worker (called on shutdown
  /// or memory pressure).
  static void disposeEventDecodeWorker() {
    _decodeWorker?.dispose();
    _decodeWorker = null;
  }

  @visibleForTesting
  static Future<List<CoreEvent>> decodePollEventsAsync(
    String raw, {
    required int byteLength,
    bool? usePersistentWorker,
  }) async {
    if (byteLength <= pollEventsIsolateThresholdBytes) {
      return _decodeEvents(_decodeResponse(raw));
    }
    final useWorker =
        usePersistentWorker ?? (Platform.environment['FLUTTER_TEST'] != 'true');
    if (!useWorker) {
      return Isolate.run(() => _decodeEvents(_decodeResponse(raw)));
    }
    try {
      final worker = await _acquireDecodeWorker();
      return await worker.decode(raw);
    } catch (_) {
      return Isolate.run(() => _decodeEvents(_decodeResponse(raw)));
    }
  }

  static List<CoreEvent> _decodeEvents(dynamic data) =>
      (data as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(CoreEvent.fromJson)
          .toList();

  @override
  Map<String, dynamic> readClipboardMedia() {
    try {
      final data = _consume(_readClipboardMedia());
      return data is Map<String, dynamic> ? data : const {'kind': 'none'};
    } catch (_) {
      return const {'kind': 'none'};
    }
  }

  @override
  Future<Map<String, dynamic>> readClipboardMediaAsync() =>
      _runInIsolate((ffi) => ffi.readClipboardMedia());

  @override
  Map<String, dynamic> getAlphaGateState() {
    try {
      final data = _consume(_getAlphaGateState());
      return data is Map<String, dynamic>
          ? data
          : const {'state': 'unknown', 'canRestore': false};
    } catch (_) {
      return const {'state': 'unknown', 'canRestore': false};
    }
  }

  @override
  void logDiag(String level, String tag, String message) {
    try {
      _call1(
        _logLine,
        jsonEncode({'level': level, 'tag': tag, 'message': message}),
      );
    } catch (_) {
      // ignore-silent-catch: avoid recursive diagnostic logging inside logDiag
    }
  }

  @override
  void uiHeartbeat(String breadcrumb, {bool paused = false}) {
    try {
      _call1(
        _uiHeartbeat,
        jsonEncode({'breadcrumb': breadcrumb, 'paused': paused}),
      );
    } catch (_) {
      // ignore-silent-catch: avoid recursive diagnostic logging inside uiHeartbeat
    }
  }

  @override
  String? getLogFilePath() {
    try {
      final data = _consume(_logPath());
      final path = data?.toString().trim() ?? '';
      return path.isEmpty ? null : path;
    } catch (_) {
      return null;
    }
  }

  @override
  ServerStatus poolStartWorkerAsync({
    required String profileId,
    String? binaryPath,
    String? appDataDir,
    bool isolated = true,
    bool disableSidecars = false,
  }) {
    final data = _call1(
      _poolStartWorkerAsync,
      jsonEncode({
        'profileId': profileId,
        'binaryPath': ?binaryPath,
        'appDataDir': ?appDataDir,
        'isolated': isolated,
        if (disableSidecars) 'disableSidecars': true,
      }),
    );
    return ServerStatus.fromJson(data as Map<String, dynamic>);
  }

  @override
  ServerStatus poolStartProbeWorkerAsync({
    required String profileId,
    String? binaryPath,
    String? appDataDir,
    bool isolated = true,
  }) =>
      poolStartWorkerAsync(
        profileId: profileId,
        binaryPath: binaryPath,
        appDataDir: appDataDir,
        isolated: isolated,
        disableSidecars: true,
      );

  @override
  ServerStatus poolStopWorker(String profileId) {
    final data = _call1(_poolStopWorker, profileId);
    return ServerStatus.fromJson(data as Map<String, dynamic>);
  }

  @override
  void poolStopAll() {
    _consume(_poolStopAll());
  }

  @override
  Map<String, ServerStatus> poolStatuses() {
    final data = _consume(_poolStatuses());
    if (data is! Map) return const {};
    final out = <String, ServerStatus>{};
    for (final entry in data.entries) {
      if (entry.value is Map<String, dynamic>) {
        out[entry.key.toString()] =
            ServerStatus.fromJson(entry.value as Map<String, dynamic>);
      }
    }
    return out;
  }

  @override
  void poolRpcAsync(
    String requestId,
    String profileId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    _call1(
      _poolRpcAsync,
      jsonEncode({
        'requestId': requestId,
        'profileId': profileId,
        'service': service,
        'method': method,
        'body': body,
      }),
    );
  }

  @override
  void poolStartStream(
    String streamId,
    String profileId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    _call1(
      _poolStreamStart,
      jsonEncode({
        'streamId': streamId,
        'profileId': profileId,
        'service': service,
        'method': method,
        'body': body,
      }),
    );
  }

  @override
  bool get supportsVoiceInput =>
      _voiceStatus != null &&
      _voiceStart != null &&
      _voiceStop != null &&
      _voiceCancel != null &&
      _voiceInstallLocal != null &&
      _voiceDeleteModel != null;

  @override
  VoiceStatus getVoiceStatus() {
    final fn = _voiceStatus;
    if (fn == null) return const VoiceStatus();
    final data = _consume(fn());
    return VoiceStatus.fromJson((data as Map<String, dynamic>?) ?? const {});
  }

  @override
  Future<VoiceStatus> getVoiceStatusAsync() =>
      _runInIsolate((ffi) => ffi.getVoiceStatus());

  @override
  VoiceState startVoiceRecording({String targetKey = 'main'}) {
    final fn = _voiceStart;
    if (fn == null) {
      throw StateError('Voice input is not supported by this native library.');
    }
    final data = _call1(fn, jsonEncode({'targetKey': targetKey}));
    return VoiceState.fromJson((data as Map<String, dynamic>?) ?? const {});
  }

  @override
  Future<VoiceState> startVoiceRecordingAsync({String targetKey = 'main'}) =>
      _runInIsolate((ffi) => ffi.startVoiceRecording(targetKey: targetKey));

  @override
  VoiceState stopVoiceRecording() {
    final fn = _voiceStop;
    if (fn == null) return const VoiceState();
    final data = _consume(fn());
    return VoiceState.fromJson((data as Map<String, dynamic>?) ?? const {});
  }

  @override
  VoiceState cancelVoiceInput() {
    final fn = _voiceCancel;
    if (fn == null) return const VoiceState();
    final data = _consume(fn());
    return VoiceState.fromJson((data as Map<String, dynamic>?) ?? const {});
  }

  @override
  VoiceState installLocalVoice({String? modelId}) {
    final fn = _voiceInstallLocal;
    if (fn == null) {
      throw StateError('Voice input is not supported by this native library.');
    }
    final data = _call1(
      fn,
      jsonEncode({if (modelId != null && modelId.isNotEmpty) 'modelId': modelId}),
    );
    return VoiceState.fromJson((data as Map<String, dynamic>?) ?? const {});
  }

  @override
  bool deleteLocalVoiceModel(String modelId) {
    final fn = _voiceDeleteModel;
    if (fn == null) return false;
    return _call1(fn, modelId) == true;
  }

  @override
  Future<bool> deleteLocalVoiceModelAsync(String modelId) =>
      _runInIsolate((ffi) => ffi.deleteLocalVoiceModel(modelId));

  @override
  bool get supportsVoiceMode =>
      _voiceModeStatus != null &&
      _voiceModeStart != null &&
      _voiceModeStop != null &&
      _voiceModeSetMuted != null &&
      _voiceModeSetSpeed != null;

  @override
  VoiceModeState getVoiceModeStatus() {
    final fn = _voiceModeStatus;
    if (fn == null) return const VoiceModeState();
    final data = _consume(fn());
    return VoiceModeState.fromJson((data as Map<String, dynamic>?) ?? const {});
  }

  @override
  VoiceModeState startVoiceMode({
    required String cascadeId,
    String? voiceName,
    double? playbackSpeed,
    int? planModel,
    String? language,
  }) {
    final fn = _voiceModeStart;
    if (fn == null) {
      throw StateError('Voice mode is not supported by this native library.');
    }
    final data = _call1(
      fn,
      jsonEncode({
        'cascadeId': cascadeId,
        if (voiceName != null && voiceName.isNotEmpty) 'voiceName': voiceName,
        'playbackSpeed': ?playbackSpeed,
        if (planModel != null && planModel > 0) 'planModel': planModel,
        if (language != null && language.isNotEmpty) 'language': language,
      }),
    );
    return VoiceModeState.fromJson((data as Map<String, dynamic>?) ?? const {});
  }

  @override
  Future<VoiceModeState> startVoiceModeAsync({
    required String cascadeId,
    String? voiceName,
    double? playbackSpeed,
    int? planModel,
    String? language,
  }) => _runInIsolate(
    (ffi) => ffi.startVoiceMode(
      cascadeId: cascadeId,
      voiceName: voiceName,
      playbackSpeed: playbackSpeed,
      planModel: planModel,
      language: language,
    ),
  );

  @override
  VoiceModeState stopVoiceMode() {
    final fn = _voiceModeStop;
    if (fn == null) return const VoiceModeState();
    final data = _consume(fn());
    return VoiceModeState.fromJson((data as Map<String, dynamic>?) ?? const {});
  }

  @override
  VoiceModeState setVoiceModeMuted(bool muted) {
    final fn = _voiceModeSetMuted;
    if (fn == null) return const VoiceModeState();
    final data = _call1(fn, jsonEncode({'muted': muted}));
    return VoiceModeState.fromJson((data as Map<String, dynamic>?) ?? const {});
  }

  @override
  VoiceModeState setVoiceModeSpeed(double speed) {
    final fn = _voiceModeSetSpeed;
    if (fn == null) return const VoiceModeState();
    final data = _call1(fn, jsonEncode({'speed': speed}));
    return VoiceModeState.fromJson((data as Map<String, dynamic>?) ?? const {});
  }

  static SoundPlaybackResult _parseSoundOutcome(dynamic raw) {
    if (raw == true) return SoundPlaybackResult.played;
    if (raw is String) {
      return switch (raw.trim().toLowerCase()) {
        'played' => SoundPlaybackResult.played,
        'suppressed' => SoundPlaybackResult.suppressed,
        _ => SoundPlaybackResult.failed,
      };
    }
    return SoundPlaybackResult.failed;
  }

  SoundPlaybackResult _playNotificationSoundSync(
    String kind, {
    double volume = 1.0,
  }) {
    final fn = _playNotificationSound;
    if (fn == null) return SoundPlaybackResult.failed;
    final ptr = kind.toNativeUtf8();
    try {
      return _parseSoundOutcome(_consume(fn(ptr, volume.clamp(0.0, 1.0))));
    } catch (_) {
      return SoundPlaybackResult.failed;
    } finally {
      calloc.free(ptr);
    }
  }

  @override
  bool playNotificationSound(String kind, {double volume = 1.0}) =>
      _playNotificationSoundSync(kind, volume: volume) ==
      SoundPlaybackResult.played;

  @override
  Future<SoundPlaybackResult> playNotificationSoundAsync(
    String kind, {
    double volume = 1.0,
  }) async {
    if (_playNotificationSound == null) {
      return SoundPlaybackResult.failed;
    }
    final clamped = volume.clamp(0.0, 1.0);
    try {
      return await _runInIsolate(
        (ffi) => ffi._playNotificationSoundSync(kind, volume: clamped),
      );
    } catch (e, stack) {
      reportCaughtError('NOTIFY_SOUND_FFI', e, stack, 'DEBUG');
      return SoundPlaybackResult.failed;
    }
  }

  @override
  bool removeProfileDir(String profileId) {
    final fn = _removeProfileDir;
    if (fn == null) return false;
    return _call1(fn, profileId) == true;
  }

  @override
  void shutdown() {
    if (_eventWakeup != null) setEventWakeup(null);
    disposeEventDecodeWorker();
    _consume(_shutdown());
  }
}

/// Persistent lazy worker isolate for decoding large (>48 KiB) FFI event JSON
/// payloads off the UI thread without per-batch isolate spawn overhead.
/// Automatically exits after 25s of inactivity to release isolate memory.
class _FfiEventDecodeWorker {
  _FfiEventDecodeWorker._(this._sendPort, this._receivePort);

  static const Duration _idleTimeout = Duration(seconds: 25);

  final SendPort _sendPort;
  final ReceivePort _receivePort;
  final Map<int, Completer<List<CoreEvent>>> _pending = {};
  int _nextId = 1;
  bool _closed = false;

  bool get isClosed => _closed;

  static Future<_FfiEventDecodeWorker> spawn() => Zone.root.run(() async {
    final receive = ReceivePort();
    final ready = Completer<SendPort>();
    late final _FfiEventDecodeWorker worker;
    receive.listen((message) {
      if (!ready.isCompleted && message is SendPort) {
        ready.complete(message);
        return;
      }
      if (message == null) {
        worker._onClosed();
        return;
      }
      if (message is List && message.length == 3) {
        final id = message[0] as int;
        final completer = worker._pending.remove(id);
        if (completer == null) return;
        final error = message[2];
        if (error != null) {
          completer.completeError(StateError(error.toString()));
        } else {
          completer.complete(message[1] as List<CoreEvent>);
        }
      }
    });
    try {
      await Isolate.spawn(
        _workerEntry,
        receive.sendPort,
        debugName: 'ffi_event_decode',
      );
      final sendPort = await ready.future;
      worker = _FfiEventDecodeWorker._(sendPort, receive);
      return worker;
    } catch (_) {
      receive.close();
      rethrow;
    }
  });

  Future<List<CoreEvent>> decode(String raw) {
    if (_closed) {
      return Future.error(StateError('FFI decode worker closed'));
    }
    final id = _nextId++;
    final completer = Completer<List<CoreEvent>>();
    _pending[id] = completer;
    _sendPort.send([id, raw]);
    return completer.future;
  }

  void dispose() {
    if (_closed) return;
    _sendPort.send(null);
    _onClosed();
  }

  void _onClosed() {
    if (_closed) return;
    _closed = true;
    _receivePort.close();
    final pending = _pending.values.toList();
    _pending.clear();
    for (final c in pending) {
      if (!c.isCompleted) {
        c.completeError(StateError('FFI decode worker closed'));
      }
    }
  }

  static void _workerEntry(SendPort replyPort) {
    final inbox = ReceivePort();
    Timer? idleTimer;
    void resetIdle() {
      idleTimer?.cancel();
      idleTimer = Timer(_idleTimeout, () {
        inbox.close();
        replyPort.send(null);
      });
    }

    resetIdle();
    inbox.listen((message) {
      if (message == null) {
        idleTimer?.cancel();
        inbox.close();
        return;
      }
      resetIdle();
      if (message is List && message.length == 2) {
        final id = message[0] as int;
        final raw = message[1] as String;
        try {
          final events = AgyCoreFfi._decodeEvents(
            AgyCoreFfi._decodeResponse(raw),
          );
          replyPort.send([id, events, null]);
        } catch (e) {
          replyPort.send([id, null, e.toString()]);
        }
      }
    });
    replyPort.send(inbox.sendPort);
  }
}

/// Offline mock backend used in widget tests or when `agy_core` DLL is absent.
class MockAgyCoreBackend extends AgyCoreBackend {
  MockAgyCoreBackend({this.loadError});

  @override
  bool get isNativeLoaded => false;

  @override
  final String? loadError;

  ClientSettings _settings = const ClientSettings(autoStartServer: false);
  ServerStatus _status = const ServerStatus(state: 'stopped');
  final List<CoreEvent> _queue = [];

  @protected
  bool get hasQueuedEvents => _queue.isNotEmpty;

  @protected
  void enqueueEvent(CoreEvent event) => _queue.add(event);

  @override
  ClientSettings init({String? dataDir}) => _settings;

  @override
  String? discoverBinary() => null;

  @override
  void startServerAsync({
    String? binaryPath,
    String? appDataDir,
    String? profileId,
    bool isolated = false,
  }) {
    _status = ServerStatus(
      state: 'error',
      lastError: loadError ?? 'Native agy_core library is not loaded',
    );
    enqueueEvent(
      CoreEvent(
        type: 'serverStatus',
        raw: {
          'type': 'serverStatus',
          'status': {
            'state': _status.state,
            'port': 0,
            'lastError': _status.lastError,
          },
        },
      ),
    );
  }

  @override
  ServerStatus stopServerAsync() {
    _status = const ServerStatus(state: 'stopped');
    return _status;
  }

  @override
  ServerStatus getServerStatus() => _status;

  @override
  List<String> getServerLogs() => const ['[Mock] agy_core native library not loaded'];

  @override
  ClientSettings getClientSettings() => _settings;

  @override
  ClientSettings saveClientSettings(ClientSettings settings) {
    _settings = settings;
    return _settings;
  }

  @override
  ClientSettings saveClientSettingsChanges(ClientSettings previous, ClientSettings next) =>
      saveClientSettings(next);

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    enqueueEvent(
      CoreEvent(
        type: 'rpcResult',
        raw: {
          'type': 'rpcResult',
          'requestId': requestId,
          'ok': false,
          'error': loadError ?? 'Native agy_core library not loaded',
        },
      ),
    );
  }

  @override
  void startStream(
    String streamId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {}

  @override
  void stopStream(String streamId) {}

  @override
  List<CoreEvent> pollEvents() {
    final copy = List<CoreEvent>.from(_queue);
    _queue.clear();
    return copy;
  }

  @override
  Future<List<CoreEvent>> pollEventsAsync() => Future.value(pollEvents());

  @override
  Map<String, dynamic> readClipboardMedia() => const {'kind': 'none'};

  @override
  Map<String, dynamic> getAlphaGateState() =>
      const {'state': 'unknown', 'canRestore': false};

  @override
  void logDiag(String level, String tag, String message) {}

  @override
  void uiHeartbeat(String breadcrumb, {bool paused = false}) {}

  @override
  String? getLogFilePath() => null;

  @override
  ServerStatus poolStartWorkerAsync({
    required String profileId,
    String? binaryPath,
    String? appDataDir,
    bool isolated = true,
  }) =>
      ServerStatus(
        state: 'error',
        lastError: loadError ?? 'Native agy_core library is not loaded',
      );

  @override
  ServerStatus poolStopWorker(String profileId) =>
      const ServerStatus(state: 'stopped');

  @override
  void poolStopAll() {}

  @override
  Map<String, ServerStatus> poolStatuses() => const {};

  @override
  void poolRpcAsync(
    String requestId,
    String profileId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    enqueueEvent(
      CoreEvent(
        type: 'rpcResult',
        raw: {
          'type': 'rpcResult',
          'requestId': requestId,
          'ok': false,
          'error': loadError ?? 'Native agy_core library not loaded',
        },
      ),
    );
  }

  @override
  void poolStartStream(
    String streamId,
    String profileId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {}

  @override
  void shutdown() {}
}
