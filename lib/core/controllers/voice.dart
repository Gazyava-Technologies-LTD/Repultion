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

  ChatDraftTarget? _capturedMainDraft;
  String? _capturedSplitCascadeId;
  String? _activeTargetKey;

  bool get isRecording => state.isRecording;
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

  Future<void> refreshVoiceStatus() async {
    if (_session.disposed || loadingStatus) return;
    loadingStatus = true;
    try {
      final fetched = _backend.getVoiceStatus();
      if (_session.disposed) return;
      status = fetched;
      final fetchedError = fetched.state.error;
      final currentError = state.error;
      final keepCurrentIdleError =
          fetched.state.isIdle &&
          (fetchedError == null || fetchedError.isEmpty) &&
          state.isIdle &&
          currentError != null &&
          currentError.isNotEmpty;
      if (!keepCurrentIdleError) {
        state = fetched.state;
      }
      statusLoaded = true;
      if (_session.settings.voiceEngine != 'local' || fetched.localReady) {
        needsLocalSetupPrompt = false;
        setupPromptTargetKey = null;
      }
      _emit();
    } catch (e, st) {
      _reportCaught('VOICE_STATUS', e, st);
    } finally {
      loadingStatus = false;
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
    if (state.isInstalling || state.isCancelling) {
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
    } else if (_session.settings.voiceEngine == 'local' && !status.localReady) {
      // Re-check disk state once in case model or binary was added externally.
      await refreshVoiceStatus();
      if (_session.disposed) return;
    }

    if (_session.settings.voiceEngine == 'local' && !status.localReady) {
      needsLocalSetupPrompt = true;
      setupPromptTargetKey = targetKey;
      _emit();
      return;
    }

    needsLocalSetupPrompt = false;
    setupPromptTargetKey = null;
    _activeTargetKey = targetKey;
    if (isSplit) {
      _capturedSplitCascadeId = _readSplitCascadeId();
      _capturedMainDraft = null;
    } else {
      _capturedMainDraft = _drafts.captureChatDraft();
      _capturedSplitCascadeId = null;
    }

    try {
      final started = _backend.startVoiceRecording(targetKey: targetKey);
      if (_session.disposed) return;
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
      final msg = e is StateError ? e.message : e.toString();
      transientError = msg;
      _reportCaught('VOICE_START', e, st);
      _emit();
    }
  }

  Future<void> stopVoiceRecording() async {
    if (_session.disposed) return;
    try {
      final next = _backend.stopVoiceRecording();
      if (_session.disposed) return;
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
    _clearCapturedTarget();
    transientError = null;
    needsLocalSetupPrompt = false;
    setupPromptTargetKey = null;
    try {
      final next = _backend.cancelVoiceInput();
      if (_session.disposed) return;
      state = next;
    } catch (e, st) {
      state = const VoiceState();
      _reportCaught('VOICE_CANCEL', e, st);
    }
    _emit();
  }

  Future<void> installLocalVoiceEngine({String? modelId}) async {
    if (_session.disposed) return;
    if (state.isCancelling) return;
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
      state = next;
      _scheduleNextPoll(onlyIfFaster: true);
      _emit();
    } catch (e, st) {
      transientError = e is StateError ? e.message : e.toString();
      _reportCaught('VOICE_INSTALL', e, st);
      _emit();
    }
  }

  Future<bool> deleteLocalVoiceModel(String modelId) async {
    if (_session.disposed) return false;
    try {
      final deleted = _backend.deleteLocalVoiceModel(modelId);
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
      );
    }
    _emit();
  }

  void handleVoiceStateEvent(Map<String, dynamic> raw) {
    if (_session.disposed) return;
    final rawState = raw['state'];
    if (rawState is! Map<String, dynamic>) return;
    final previousPhase = state.phase;
    final next = VoiceState.fromJson(rawState);
    state = next;
    if (next.error != null && next.error!.isNotEmpty) {
      transientError = null;
    }
    if (next.isIdle && previousPhase != VoicePhase.idle) {
      _clearCapturedTarget();
      if (previousPhase == VoicePhase.installing ||
          previousPhase == VoicePhase.cancelling) {
        unawaited(refreshVoiceStatus());
      }
    }
    _emit();
  }

  void handleVoiceTranscriptEvent(Map<String, dynamic> raw) {
    if (_session.disposed) return;
    final targetKey =
        raw['targetKey']?.toString() ?? _activeTargetKey ?? 'main';
    final text = raw['text']?.toString().trim() ?? '';
    if (text.isEmpty) return;

    final mainTarget = _capturedMainDraft;
    final splitTarget = _capturedSplitCascadeId;
    _clearCapturedTarget();

    // If the user switched conversations while transcribing, write into the captured draft.
    if (targetKey == 'main' && mainTarget != null) {
      final liveTarget = _drafts.captureChatDraft();
      if (liveTarget.key != mainTarget.key ||
          liveTarget.accountRevision != mainTarget.accountRevision) {
        _appendVoiceToMainDraft(mainTarget, text);
        return;
      }
    }
    if (targetKey == 'split' &&
        splitTarget != null &&
        splitTarget != _readSplitCascadeId()) {
      final existing = _drafts.getDraftText(splitTarget, split: true);
      final next = _joinTranscript(existing, text);
      _drafts.setDraftText(splitTarget, next, split: true);
      return;
    }

    final handler = _transcriptHandlers[targetKey];
    if (handler != null && handler(text)) {
      return;
    }

    if (targetKey == 'split') {
      final id = splitTarget ?? _readSplitCascadeId();
      if (id != null) {
        final existing = _drafts.getDraftText(id, split: true);
        _drafts.setDraftText(id, _joinTranscript(existing, text), split: true);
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
    _capturedSplitCascadeId = null;
    _activeTargetKey = null;
  }

  void dispose() {
    _transcriptHandlers.clear();
    _clearCapturedTarget();
  }
}
