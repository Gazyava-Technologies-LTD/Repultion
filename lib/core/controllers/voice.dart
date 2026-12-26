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
  });

  final AgyCoreBackend _backend;
  final ServerSession _session;
  final ChatDrafts _drafts;
  final NotifyChanges _notify;
  final ReportCaught _reportCaught;
  final String? Function() _readSplitCascadeId;
  final void Function({bool onlyIfFaster}) _scheduleNextPoll;
  final void Function(String) _setInAppNotice;

  final Map<String, VoiceTranscriptHandler> _transcriptHandlers = {};

  VoiceStatus status = const VoiceStatus();
  VoiceState state = const VoiceState();
  bool statusLoaded = false;
  bool loadingStatus = false;
  bool needsLocalSetupPrompt = false;
  String? setupPromptTargetKey;
  String? transientError;
  String liveInterimText = '';

  ChatDraftTarget? _capturedMainDraft;
  ChatDraftTarget? _capturedSplitDraft;
  String? _activeTargetKey;
  int? _capturedTargetGeneration;
  int _currentGeneration = 0;
  int _startCancelEpoch = 0;
  Future<void>? _refreshStatusFuture;
  bool _droppedAfterCancel = false;
  bool _startingRecording = false;

  bool get isRecording => state.isRecording;
  bool get isStartingRecording => _startingRecording;
  bool get isTranscribing => state.isTranscribing;
  bool get isInstalling => state.isInstalling;
  bool get isCancelling => state.isCancelling;
  bool get isActive => state.isActive;

  String? get activeError => transientError ?? state.error;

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

    _deliverTranscript(
      targetKey,
      text,
      clearTarget: !state.isRecording,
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
    _transcriptHandlers.clear();
    _clearCapturedTarget();
  }
}
