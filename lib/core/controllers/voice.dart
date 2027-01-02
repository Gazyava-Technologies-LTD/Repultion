import 'dart:async';

import 'package:flutter/foundation.dart';

import '../agy_ffi.dart';
import '../chat/drafts.dart';
import '../models.dart';
import '../session.dart';

typedef VoiceTranscriptHandler = bool Function(String transcript);

class VoiceController {
  VoiceController({
    required this._backend,
    required this._session,
    required this._drafts,
    required this._notify,
    required this._reportCaught,
    required this._readSplitCascadeId,
    required this._scheduleNextPoll,
    required this._setInAppNotice,
    this._readActiveCascadeId,
    this._readServerRunning,
    this._createNewConversation,
    this._readSettings,
    this._updateClientSettings,
    this._rpc,
    this._startStream,
    this._stopStream,
  });

  final AgyCoreBackend _backend;
  final ServerSession _session;
  final ChatDrafts _drafts;
  final NotifyChanges _notify;
  final ReportCaught _reportCaught;
  final String? Function() _readSplitCascadeId;
  final void Function({bool onlyIfFaster}) _scheduleNextPoll;
  final void Function(String) _setInAppNotice;
  final String? Function()? _readActiveCascadeId;
  final bool Function()? _readServerRunning;
  final Future<String?> Function()? _createNewConversation;
  final ClientSettings Function()? _readSettings;
  final void Function(ClientSettings)? _updateClientSettings;
  final RpcCall? _rpc;
  final void Function(String, String, String, Map<String, dynamic>)?
  _startStream;
  final void Function(String)? _stopStream;

  static const String narrationStreamId = 'narration';

  final Map<String, VoiceTranscriptHandler> _transcriptHandlers = {};

  VoiceStatus status = const VoiceStatus();
  VoiceState state = const VoiceState();
  VoiceModeState voiceModeState = const VoiceModeState();
  NarrationState narrationState = const NarrationState();
  bool statusLoaded = false;
  bool loadingStatus = false;
  bool needsLocalSetupPrompt = false;
  String? setupPromptTargetKey;
  String? transientError;
  String? voiceModeTransientError;
  String liveInterimText = '';

  ChatDraftTarget? _capturedMainDraft;
  ChatDraftTarget? _capturedSplitDraft;
  String? _activeTargetKey;
  int? _capturedTargetGeneration;
  int _currentGeneration = 0;
  int _voiceModeGeneration = 0;
  int _startCancelEpoch = 0;
  int _voiceModeCancelEpoch = 0;
  Future<void>? _refreshStatusFuture;
  bool _droppedAfterCancel = false;
  bool _startingRecording = false;
  bool _startingVoiceMode = false;
  bool _creatingVoiceModeConversation = false;
  String? _startingVoiceModeCascadeId;

  bool get supportsVoiceMode => _backend.supportsVoiceMode;
  bool get isRecording => state.isRecording;
  bool get isStartingRecording => _startingRecording;
  bool get isTranscribing => state.isTranscribing;
  bool get isInstalling => state.isInstalling;
  bool get isCancelling => state.isCancelling;
  bool get isVoiceModeActive => voiceModeState.isActive;
  bool get isStartingVoiceMode => _startingVoiceMode;
  bool get isActive => state.isActive || voiceModeState.isActive;

  String? get activeError => transientError ?? state.error;
  String? get activeVoiceModeError =>
      voiceModeTransientError ?? voiceModeState.error;

  VoidCallback registerTranscriptHandler(
    String targetKey,
    VoiceTranscriptHandler handler,
  ) {
    _transcriptHandlers[targetKey] = handler;
    return () {
      if (identical(_transcriptHandlers[targetKey], handler)) {
        _transcriptHandlers.remove(targetKey);
      }
    };
  }

  void _emit() {
    if (_session.disposed) return;
    _notify({ChangeSlice.voice});
  }

  Future<void> refreshVoiceStatus() {
    if (_session.disposed) return Future<void>.value();
    final inFlight = _refreshStatusFuture;
    if (inFlight != null) return inFlight;
    final future = _refreshVoiceStatusImpl();
    _refreshStatusFuture = future;
    return future;
  }

  Future<void> _refreshVoiceStatusImpl() async {
    loadingStatus = true;
    try {
      final fetched = await _backend.getVoiceStatusAsync();
      if (_session.disposed) return;
      status = fetched;
      final fetchedState = fetched.state;
      if (fetchedState.generation >= _currentGeneration) {
        _currentGeneration = fetchedState.generation;
        final fetchedError = fetchedState.error;
        final currentError = state.error;
        final keepCurrentIdleError =
            fetchedState.isIdle &&
            (fetchedError == null || fetchedError.isEmpty) &&
            state.isIdle &&
            currentError != null &&
            currentError.isNotEmpty;
        if (!keepCurrentIdleError) {
          state = fetchedState;
        }
      }
      statusLoaded = true;
      needsLocalSetupPrompt = false;
      setupPromptTargetKey = null;
      _emit();
    } catch (e, st) {
      _reportCaught('VOICE_STATUS', e, st);
    } finally {
      loadingStatus = false;
      _refreshStatusFuture = null;
    }
  }

  Future<void> toggleVoiceInput({
    String targetKey = 'main',
    bool isSplit = false,
  }) async {
    if (_session.disposed) return;
    transientError = null;

    if (state.isRecording) {
      if (state.targetKey == null || state.targetKey == targetKey) {
        await stopVoiceRecording();
      }
      return;
    }
    if (state.isTranscribing) {
      if (state.targetKey == null || state.targetKey == targetKey) {
        cancelVoiceInput();
      }
      return;
    }
    if (state.isInstalling || state.isCancelling || _startingRecording) {
      return;
    }

    if (!_backend.supportsVoiceInput) {
      transientError =
          'Voice input requires the updated native agy_core library.';
      _emit();
      return;
    }

    if (voiceModeState.isActive || _startingVoiceMode) {
      stopVoiceMode();
    }

    if (!statusLoaded) {
      await refreshVoiceStatus();
      if (_session.disposed) return;
    }

    if (state.isRecording ||
        state.isTranscribing ||
        state.isInstalling ||
        state.isCancelling ||
        _startingRecording) {
      return;
    }

    _startingRecording = true;
    final cancelEpoch = _startCancelEpoch;
    needsLocalSetupPrompt = false;
    setupPromptTargetKey = null;
    liveInterimText = '';
    _activeTargetKey = targetKey;
    if (isSplit) {
      _capturedSplitDraft = _drafts.captureSplitDraft(_readSplitCascadeId());
      _capturedMainDraft = null;
    } else {
      _capturedMainDraft = _drafts.captureChatDraft();
      _capturedSplitDraft = null;
    }

    try {
      final started = await _backend.startVoiceRecordingAsync(
        targetKey: targetKey,
      );
      if (_session.disposed) {
        if (started.isRecording || started.isTranscribing) {
          try {
            _backend.cancelVoiceInput();
          } catch (e, st) {
            _reportCaught('VOICE_CANCEL', e, st);
          }
        }
        return;
      }
      if (_startCancelEpoch != cancelEpoch) {
        _clearCapturedTarget();
        if (started.isRecording || started.isTranscribing) {
          try {
            final cancelled = _backend.cancelVoiceInput();
            if (cancelled.generation > _currentGeneration) {
              _currentGeneration = cancelled.generation;
            }
            if (started.generation > _currentGeneration) {
              _currentGeneration = started.generation;
            }
            state = cancelled.generation < _currentGeneration
                ? VoiceState(
                    phase: cancelled.phase,
                    targetKey: cancelled.targetKey,
                    level: cancelled.level,
                    elapsedMs: cancelled.elapsedMs,
                    progress: cancelled.progress,
                    statusMessage: cancelled.statusMessage,
                    error: cancelled.error,
                    generation: _currentGeneration,
                  )
                : cancelled;
          } catch (e, st) {
            _reportCaught('VOICE_CANCEL', e, st);
          }
          _emit();
        }
        return;
      }
      if (started.generation < _currentGeneration) {
        _clearCapturedTarget();
        return;
      }
      _droppedAfterCancel = false;
      _currentGeneration = started.generation;
      _capturedTargetGeneration = started.generation;
      state = started;
      status = VoiceStatus(
        runtimeInstalled: status.runtimeInstalled,
        runtimePath: status.runtimePath,
        runtimeVersion: status.runtimeVersion,
        activeModelId: status.activeModelId,
        activeModelInstalled: status.activeModelInstalled,
        models: status.models,
        devices: status.devices,
        state: started,
      );
      _scheduleNextPoll(onlyIfFaster: true);
      _emit();
    } catch (e, st) {
      _clearCapturedTarget();
      if (_startCancelEpoch != cancelEpoch) return;
      final msg = e is StateError ? e.message : e.toString();
      transientError = msg;
      _reportCaught('VOICE_START', e, st);
      _emit();
    } finally {
      _startingRecording = false;
    }
  }

  Future<void> stopVoiceRecording() async {
    if (_session.disposed) return;
    try {
      final next = _backend.stopVoiceRecording();
      if (_session.disposed) return;
      if (next.generation < _currentGeneration) return;
      _currentGeneration = next.generation;
      if (next.isTranscribing &&
          _capturedTargetGeneration != null &&
          next.generation >= _capturedTargetGeneration!) {
        _capturedTargetGeneration = next.generation;
      }
      state = next;
      _scheduleNextPoll(onlyIfFaster: true);
      _emit();
    } catch (e, st) {
      transientError = e is StateError ? e.message : e.toString();
      _reportCaught('VOICE_STOP', e, st);
      _emit();
    }
  }

  void cancelVoiceInput() {
    if (_session.disposed) return;
    _startCancelEpoch++;
    _droppedAfterCancel = true;
    _clearCapturedTarget();
    liveInterimText = '';
    transientError = null;
    needsLocalSetupPrompt = false;
    setupPromptTargetKey = null;
    try {
      final next = _backend.cancelVoiceInput();
      if (_session.disposed) return;
      if (next.generation > _currentGeneration) {
        _currentGeneration = next.generation;
      }
      state = next.generation < _currentGeneration
          ? VoiceState(
              phase: next.phase,
              targetKey: next.targetKey,
              level: next.level,
              elapsedMs: next.elapsedMs,
              progress: next.progress,
              statusMessage: next.statusMessage,
              error: next.error,
              generation: _currentGeneration,
            )
          : next;
    } catch (e, st) {
      state = VoiceState(generation: _currentGeneration);
      _reportCaught('VOICE_CANCEL', e, st);
    }
    _emit();
  }

  Future<void> installLocalVoiceEngine({String? modelId}) async {
    if (_session.disposed) return;
    if (state.isInstalling || state.isCancelling) return;
    if (!_backend.supportsVoiceInput) {
      transientError =
          'Voice input requires the updated native agy_core library.';
      _emit();
      return;
    }

    if (voiceModeState.isActive || _startingVoiceMode) {
      stopVoiceMode();
    }
    transientError = null;
    needsLocalSetupPrompt = false;
    setupPromptTargetKey = null;
    try {
      final next = _backend.installLocalVoice(
        modelId: modelId ?? _session.settings.voiceModelId,
      );
      if (_session.disposed) return;
      if (next.generation >= _currentGeneration) {
        _currentGeneration = next.generation;
        state = next;
      }
      _scheduleNextPoll(onlyIfFaster: true);
      _emit();
    } catch (e, st) {
      transientError = e is StateError ? e.message : e.toString();
      _reportCaught('VOICE_INSTALL', e, st);
      _emit();
    }
  }

  Future<bool> deleteLocalVoiceModel(String modelId) async {
    if (_session.disposed || state.isInstalling || state.isCancelling) {
      return false;
    }
    try {
      final deleted = await _backend.deleteLocalVoiceModelAsync(modelId);
      if (_session.disposed) return false;
      await refreshVoiceStatus();
      return deleted;
    } catch (e, st) {
      transientError = e is StateError ? e.message : e.toString();
      _reportCaught('VOICE_DELETE_MODEL', e, st);
      _emit();
      return false;
    }
  }

  void dismissVoicePrompt() {
    if (!needsLocalSetupPrompt && setupPromptTargetKey == null) return;
    needsLocalSetupPrompt = false;
    setupPromptTargetKey = null;
    _emit();
  }

  void dismissVoiceError() {
    if (transientError == null && state.error == null) return;
    transientError = null;
    if (state.error != null) {
      state = VoiceState(
        phase: state.phase,
        targetKey: state.targetKey,
        level: state.level,
        elapsedMs: state.elapsedMs,
        progress: state.progress,
        statusMessage: state.statusMessage,
        generation: state.generation,
      );
    }
    _emit();
  }

  Future<void> toggleVoiceMode() async {
    if (_session.disposed) return;
    if (voiceModeState.isActive || _startingVoiceMode) {
      stopVoiceMode();
      return;
    }
    await startVoiceMode();
  }

  Future<void> startVoiceMode() async {
    if (_session.disposed || voiceModeState.isActive || _startingVoiceMode) {
      return;
    }
    voiceModeTransientError = null;
    if (!_backend.supportsVoiceMode) {
      voiceModeTransientError =
          'Voice mode requires the updated native agy_core library.';
      _emit();
      return;
    }
    if (!(_readServerRunning?.call() ?? _session.serverStatus.isRunning)) {
      voiceModeTransientError = 'Start language_server before using Voice mode.';
      _emit();
      return;
    }
    if (state.isActive || _startingRecording) {
      cancelVoiceInput();
    }

    _startingVoiceMode = true;
    final cancelEpoch = _voiceModeCancelEpoch;
    final settings = _session.settings;
    voiceModeState = VoiceModeState(
      phase: VoiceModePhase.connecting,
      cascadeId: _readActiveCascadeId?.call(),
      statusMessage: 'Connecting…',
      playbackSpeed: settings.voiceModeSpeed,
      voiceName: settings.voiceModeVoice.isEmpty
          ? null
          : settings.voiceModeVoice,
      generation: _voiceModeGeneration,
    );
    _emit();

    try {
      var cascadeId = _readActiveCascadeId?.call();
      if (cascadeId == null || cascadeId.trim().isEmpty) {
        _creatingVoiceModeConversation = true;
        try {
          cascadeId = await _createNewConversation?.call();
        } finally {
          _creatingVoiceModeConversation = false;
        }
        if (_session.disposed || _voiceModeCancelEpoch != cancelEpoch) {
          return;
        }
        final activeAfterCreate = _readActiveCascadeId?.call();
        if (activeAfterCreate != null &&
            activeAfterCreate.isNotEmpty &&
            activeAfterCreate != cascadeId) {
          return;
        }
      }
      if (cascadeId == null || cascadeId.trim().isEmpty) {
        voiceModeState = VoiceModeState(
          playbackSpeed: settings.voiceModeSpeed,
          voiceName: settings.voiceModeVoice.isEmpty
              ? null
              : settings.voiceModeVoice,
          generation: _voiceModeGeneration,
        );
        voiceModeTransientError =
            'Could not create a conversation for Voice mode.';
        _emit();
        return;
      }

      _startingVoiceModeCascadeId = cascadeId;
      final started = await _backend.startVoiceModeAsync(
        cascadeId: cascadeId,
        voiceName: settings.voiceModeVoice.isEmpty
            ? null
            : settings.voiceModeVoice,
        playbackSpeed: settings.voiceModeSpeed,
        language: settings.voiceLanguage,
      );
      if (_session.disposed) {
        if (started.isActive) {
          try {
            _backend.stopVoiceMode();
          } catch (e, st) {
            _reportCaught('VOICE_MODE_STOP', e, st);
          }
        }
        return;
      }
      final currentActiveId = _readActiveCascadeId?.call();
      final switchedAway =
          currentActiveId != null &&
          currentActiveId.isNotEmpty &&
          currentActiveId != cascadeId;
      if (_voiceModeCancelEpoch != cancelEpoch || switchedAway) {
        if (started.isActive) {
          try {
            final stopped = _backend.stopVoiceMode();
            if (stopped.generation >= _voiceModeGeneration) {
              _voiceModeGeneration = stopped.generation;
              voiceModeState = stopped;
            }
          } catch (e, st) {
            _reportCaught('VOICE_MODE_STOP', e, st);
          }
          _emit();
        }
        return;
      }
      if (started.generation >= _voiceModeGeneration) {
        _voiceModeGeneration = started.generation;
        voiceModeState = started;
      }
      _scheduleNextPoll(onlyIfFaster: true);
      _emit();
    } catch (e, st) {
      if (_voiceModeCancelEpoch != cancelEpoch) return;
      voiceModeState = VoiceModeState(
        playbackSpeed: settings.voiceModeSpeed,
        voiceName: settings.voiceModeVoice.isEmpty
            ? null
            : settings.voiceModeVoice,
        generation: _voiceModeGeneration,
      );
      voiceModeTransientError = e is StateError ? e.message : e.toString();
      _reportCaught('VOICE_MODE_START', e, st);
      _emit();
    } finally {
      _startingVoiceMode = false;
      _creatingVoiceModeConversation = false;
      _startingVoiceModeCascadeId = null;
    }
  }

  /// Stops an active or connecting Voice mode session when the user switches
  /// to a different conversation or starts a fresh draft so audio never stays
  /// bound to the previous conversation.
  void handleActiveConversationChanged(String? nextCascadeId) {
    if (_session.disposed) return;
    if (!voiceModeState.isActive && !_startingVoiceMode) return;
    final boundId = voiceModeState.cascadeId ?? _startingVoiceModeCascadeId;
    if (_creatingVoiceModeConversation &&
        boundId == null &&
        nextCascadeId != null &&
        nextCascadeId.isNotEmpty) {
      _startingVoiceModeCascadeId = nextCascadeId;
      return;
    }
    if (nextCascadeId != null &&
        nextCascadeId.isNotEmpty &&
        boundId != null &&
        boundId == nextCascadeId) {
      return;
    }
    stopVoiceMode();
  }

  void stopVoiceMode() {
    if (_session.disposed) return;
    _voiceModeCancelEpoch++;
    voiceModeTransientError = null;
    try {
      final next = _backend.stopVoiceMode();
      if (_session.disposed) return;
      if (next.generation >= _voiceModeGeneration) {
        _voiceModeGeneration = next.generation;
        voiceModeState = next;
      } else {
        voiceModeState = VoiceModeState(
          playbackSpeed: voiceModeState.playbackSpeed,
          voiceName: voiceModeState.voiceName,
          generation: _voiceModeGeneration,
        );
      }
    } catch (e, st) {
      voiceModeState = VoiceModeState(
        playbackSpeed: voiceModeState.playbackSpeed,
        voiceName: voiceModeState.voiceName,
        generation: _voiceModeGeneration,
      );
      _reportCaught('VOICE_MODE_STOP', e, st);
    }
    _emit();
  }

  void toggleVoiceModeMute() {
    if (_session.disposed || !voiceModeState.isActive) return;
    final nextMuted = !voiceModeState.muted;
    try {
      final next = _backend.setVoiceModeMuted(nextMuted);
      if (_session.disposed) return;
      if (next.generation >= _voiceModeGeneration) {
        _voiceModeGeneration = next.generation;
        voiceModeState = next;
      }
    } catch (e, st) {
      _reportCaught('VOICE_MODE_MUTE', e, st);
    }
    _emit();
  }

  void setVoiceModeSpeed(double speed) {
    if (_session.disposed) return;
    final clamped = speed.clamp(0.5, 2.5);
    final currentSettings = _readSettings?.call() ?? _session.settings;
    _updateClientSettings?.call(
      currentSettings.copyWith(voiceModeSpeed: clamped),
    );
    if (!voiceModeState.isActive) {
      voiceModeState = VoiceModeState(
        playbackSpeed: clamped,
        voiceName: voiceModeState.voiceName,
        generation: _voiceModeGeneration,
      );
      _emit();
      return;
    }
    try {
      final next = _backend.setVoiceModeSpeed(clamped);
      if (_session.disposed) return;
      if (next.generation >= _voiceModeGeneration) {
        _voiceModeGeneration = next.generation;
        voiceModeState = next;
      }
    } catch (e, st) {
      _reportCaught('VOICE_MODE_SPEED', e, st);
    }
    _emit();
  }

  void cycleVoiceModeSpeed() {
    final current = voiceModeState.isActive
        ? voiceModeState.playbackSpeed
        : _session.settings.voiceModeSpeed;
    var nextIndex = 0;
    for (var i = 0; i < kVoiceModeSpeeds.length; i++) {
      if ((kVoiceModeSpeeds[i] - current).abs() < 0.05) {
        nextIndex = (i + 1) % kVoiceModeSpeeds.length;
        break;
      }
    }
    setVoiceModeSpeed(kVoiceModeSpeeds[nextIndex]);
  }

  final Map<String, int> _voicePreviewCounters = {};

  /// Plays one of the 3 official Antigravity 2.0 voice preview samples
  /// (`voices/<name>_<1..3>.mp3`) embedded in `language_server`, cycling
  /// through samples 1 -> 2 -> 3 on consecutive clicks.
  bool previewVoicePreset(String voiceName) {
    final trimmed = voiceName.trim();
    final effective = trimmed.isEmpty ? 'Fola' : trimmed;
    final lower = effective.toLowerCase();
    if (!kVoiceModePresets.any((p) => p.name.toLowerCase() == lower)) {
      return false;
    }
    final count = _voicePreviewCounters[lower] ?? 0;
    final sample = (count % 3) + 1;
    _voicePreviewCounters[lower] = count + 1;
    return _backend.playNotificationSound(
      'voice:$lower:$sample',
      volume: 0.9,
    );
  }

  void dismissVoiceModeError() {
    if (voiceModeTransientError == null && voiceModeState.error == null) return;
    voiceModeTransientError = null;
    if (voiceModeState.error != null) {
      voiceModeState = VoiceModeState(
        phase: voiceModeState.phase,
        cascadeId: voiceModeState.cascadeId,
        muted: voiceModeState.muted,
        micLevel: voiceModeState.micLevel,
        agentLevel: voiceModeState.agentLevel,
        elapsedMs: voiceModeState.elapsedMs,
        userTranscript: voiceModeState.userTranscript,
        agentTranscript: voiceModeState.agentTranscript,
        statusMessage: voiceModeState.statusMessage,
        playbackSpeed: voiceModeState.playbackSpeed,
        voiceName: voiceModeState.voiceName,
        generation: voiceModeState.generation,
      );
    }
    _emit();
  }

  void handleVoiceModeStateEvent(Map<String, dynamic> raw) {
    if (_session.disposed) return;
    final rawState = raw['state'];
    if (rawState is! Map<String, dynamic>) return;
    final next = VoiceModeState.fromJson(rawState);
    if (next.generation < _voiceModeGeneration) {
      return;
    }
    _voiceModeGeneration = next.generation;
    voiceModeState = next;
    if (next.error != null && next.error!.isNotEmpty) {
      voiceModeTransientError = null;
    }
    _emit();
  }

  void handleVoiceStateEvent(Map<String, dynamic> raw) {
    if (_session.disposed) return;
    final rawState = raw['state'];
    if (rawState is! Map<String, dynamic>) return;
    final next = VoiceState.fromJson(rawState);
    if (next.generation < _currentGeneration) {
      return;
    }
    final previousPhase = state.phase;
    _currentGeneration = next.generation;
    state = next;
    if (next.error != null && next.error!.isNotEmpty) {
      transientError = null;
    }
    if (next.isTranscribing &&
        _capturedTargetGeneration != null &&
        next.generation >= _capturedTargetGeneration!) {
      _capturedTargetGeneration = next.generation;
    }
    if (next.isIdle && previousPhase != VoicePhase.idle) {
      final leftoverInterim = liveInterimText.trim();
      final targetKey = next.targetKey ?? _activeTargetKey ?? 'main';
      liveInterimText = '';
      if (leftoverInterim.isNotEmpty &&
          !_droppedAfterCancel &&
          (next.error == null || next.error!.isEmpty)) {
        _deliverTranscript(targetKey, leftoverInterim, clearTarget: true);
      } else if (_capturedTargetGeneration == null ||
          next.generation > _capturedTargetGeneration!) {
        _clearCapturedTarget();
      }
      if (previousPhase == VoicePhase.installing ||
          previousPhase == VoicePhase.cancelling) {
        unawaited(refreshVoiceStatus());
      }
    }
    _emit();
  }

  void handleVoiceTranscriptEvent(Map<String, dynamic> raw) {
    if (_session.disposed || _droppedAfterCancel) return;
    final transcript = VoiceTranscript.fromJson(raw);
    if (transcript.generation < _currentGeneration) return;
    final targetKey = transcript.targetKey.isNotEmpty
        ? transcript.targetKey
        : (_activeTargetKey ?? 'main');
    final text = transcript.text.trim();
    if (!transcript.isFinal) {
      if (text != liveInterimText) {
        liveInterimText = text;
        _emit();
      }
      return;
    }
    if (liveInterimText.isNotEmpty) {
      liveInterimText = '';
      _emit();
    }
    if (text.isEmpty) return;

    // Keep the captured draft target until the voice session transitions to
    // idle (or is cancelled) so multiple final fragments after Stop stay bound
    // to the originating draft even if the user switched conversations.
    _deliverTranscript(
      targetKey,
      text,
      clearTarget: false,
    );
  }

  void _deliverTranscript(
    String targetKey,
    String text, {
    required bool clearTarget,
  }) {
    final mainTarget = _capturedMainDraft;
    final splitTarget = _capturedSplitDraft;
    if (clearTarget) {
      _clearCapturedTarget();
    }

    // If the user switched conversations or accounts while transcribing, keep
    // the transcript bound to the captured draft instead of leaking it.
    if (targetKey == 'main' && mainTarget != null) {
      final liveTarget = _drafts.captureChatDraft();
      if (liveTarget.key != mainTarget.key ||
          liveTarget.accountRevision != mainTarget.accountRevision) {
        _appendVoiceToMainDraft(mainTarget, text);
        return;
      }
    }
    if (targetKey == 'split' && splitTarget != null) {
      if (!_drafts.isSameAccount(splitTarget)) {
        return;
      }
      final liveId = _readSplitCascadeId();
      if (liveId == null ||
          _drafts.draftKey(liveId, split: true) != splitTarget.key) {
        _appendVoiceToSplitDraft(splitTarget, text);
        return;
      }
    }

    final handler = _transcriptHandlers[targetKey];
    if (handler != null && handler(text)) {
      return;
    }

    if (targetKey == 'split') {
      if (splitTarget != null) {
        _appendVoiceToSplitDraft(splitTarget, text);
      } else {
        final id = _readSplitCascadeId();
        if (id != null) {
          final existing = _drafts.getDraftText(id, split: true);
          _drafts.setDraftText(id, _joinTranscript(existing, text), split: true);
        }
      }
    } else {
      _appendVoiceToMainDraft(mainTarget ?? _drafts.captureChatDraft(), text);
    }
  }

  void _appendVoiceToMainDraft(ChatDraftTarget target, String text) {
    if (!_drafts.isSameAccount(target)) return;
    final createdId = _drafts.createdConversationFor(target);
    if (createdId != null) {
      final key = _drafts.draftKey(createdId);
      final existing = _drafts.draftTexts[key] ?? '';
      _drafts.writeDraftText(key, _joinTranscript(existing, text));
      return;
    }
    if (_drafts.isCurrentDraft(target)) {
      final existing = _drafts.draftTexts[target.key] ?? '';
      _drafts.writeDraftText(target.key, _joinTranscript(existing, text));
      return;
    }
    final current = _drafts.captureChatDraft();
    final existing = _drafts.draftTexts[current.key] ?? '';
    _drafts.writeDraftText(current.key, _joinTranscript(existing, text));
    _setInAppNotice('Voice text added to the current draft');
  }

  void _appendVoiceToSplitDraft(ChatDraftTarget target, String text) {
    if (!_drafts.isSameAccount(target)) return;
    final existing = _drafts.draftTexts[target.key] ?? '';
    _drafts.writeDraftText(target.key, _joinTranscript(existing, text));
  }

  static String _joinTranscript(String existing, String transcript) {
    if (existing.isEmpty) return transcript;
    final needsSpace =
        !existing.endsWith(' ') &&
        !existing.endsWith('\n') &&
        !existing.endsWith('\t');
    return needsSpace ? '$existing $transcript' : '$existing$transcript';
  }

  void _clearCapturedTarget() {
    _capturedMainDraft = null;
    _capturedSplitDraft = null;
    _activeTargetKey = null;
    _capturedTargetGeneration = null;
  }

  void dispose() {
    _stopStream?.call(narrationStreamId);
    _transcriptHandlers.clear();
    _clearCapturedTarget();
  }

  /// Starts a streaming narration session via `StartNarration`.
  bool startNarration({required String userText}) {
    final text = userText.trim();
    final start = _startStream;
    if (text.isEmpty ||
        start == null ||
        (_readServerRunning?.call() ?? _session.serverStatus.isRunning) !=
            true) {
      return false;
    }
    _stopStream?.call(narrationStreamId);
    narrationState = const NarrationState(active: true);
    start(narrationStreamId, kLanguageServerService, 'StartNarration', {
      'userText': text,
    });
    _notify({ChangeSlice.voice});
    return true;
  }

  void applyNarrationEvent(
    String streamId,
    Map<String, dynamic> payload,
    Set<ChangeSlice> slices,
  ) {
    if (streamId != narrationStreamId) return;
    final readyRaw = payload['ready'];
    if (readyRaw is Map) {
      final sid = (readyRaw['sessionId'] ?? readyRaw['session_id'] ?? '')
          .toString()
          .trim();
      narrationState = narrationState.copyWith(
        active: true,
        ready: true,
        sessionId: sid.isNotEmpty ? sid : narrationState.sessionId,
      );
      slices.add(ChangeSlice.voice);
    }
    final audioRaw = payload['audio'];
    if (audioRaw is Map) {
      final data =
          (audioRaw['data'] ?? audioRaw['audioData'] ?? audioRaw['pcm'] ?? '')
              .toString();
      narrationState = narrationState.copyWith(
        active: true,
        audioChunksReceived: narrationState.audioChunksReceived + 1,
        lastAudioBase64: data.isNotEmpty ? data : narrationState.lastAudioBase64,
      );
      slices.add(ChangeSlice.voice);
    }
    if (payload['complete'] != null) {
      narrationState = narrationState.copyWith(active: false, complete: true);
      _stopStream?.call(narrationStreamId);
      slices.add(ChangeSlice.voice);
    }
  }

  /// Sends an additional turn to an active narration session via `SendNarrationTurn`.
  Future<bool> sendNarrationTurn({
    String? sessionId,
    required String text,
    String role = 'user',
    bool turnComplete = true,
  }) async {
    final rpc = _rpc;
    final sid = (sessionId ?? narrationState.sessionId).trim();
    final body = text.trim();
    if (rpc == null ||
        sid.isEmpty ||
        body.isEmpty ||
        !_session.serverStatus.isRunning) {
      return false;
    }
    try {
      await rpc('SendNarrationTurn', {
        'sessionId': sid,
        'text': body,
        'role': role.trim().isNotEmpty ? role.trim() : 'user',
        'turnComplete': turnComplete,
      });
      return true;
    } catch (e) {
      _reportCaught('SEND_NARRATION_TURN', e);
      return false;
    }
  }

  /// Ends an active narration session via `EndNarration`.
  Future<bool> endNarration({String? sessionId}) async {
    final rpc = _rpc;
    final sid = (sessionId ?? narrationState.sessionId).trim();
    _stopStream?.call(narrationStreamId);
    narrationState = narrationState.copyWith(active: false, complete: true);
    _notify({ChangeSlice.voice});
    if (rpc == null || sid.isEmpty || !_session.serverStatus.isRunning) {
      return false;
    }
    try {
      await rpc('EndNarration', {'sessionId': sid});
      return true;
    } catch (e) {
      _reportCaught('END_NARRATION', e, null, 'DEBUG');
      return false;
    }
  }

  /// Fetches voice call debug session records via `GetVoiceCallDebug`.
  Future<List<VoiceCallDebugSession>> getVoiceCallDebug({
    String? cascadeId,
  }) async {
    final rpc = _rpc;
    final cid = (cascadeId ?? _readActiveCascadeId?.call() ?? '').trim();
    if (rpc == null || cid.isEmpty || !_session.serverStatus.isRunning) {
      return const [];
    }
    try {
      final resp = await rpc('GetVoiceCallDebug', {'cascadeId': cid});
      final raw = resp['sessions'] as List<dynamic>? ?? const [];
      return List<VoiceCallDebugSession>.unmodifiable(
        raw
            .whereType<Map<String, dynamic>>()
            .map(VoiceCallDebugSession.fromJson),
      );
    } catch (e) {
      _reportCaught('VOICE_CALL_DEBUG', e, null, 'DEBUG');
      return const [];
    }
  }
}
