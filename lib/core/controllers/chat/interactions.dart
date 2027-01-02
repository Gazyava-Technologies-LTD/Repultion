part of '../chat.dart';

extension ChatControllerInteractions on ChatController {
  Future<void> deleteConversation(String cascadeId) async {
    if (!_session.serverStatus.isRunning) return;
    final isCurrent = captureConversationContext();
    if (!isCurrent()) return;
    try {
      await _rpc('DeleteCascadeTrajectory', {'cascadeId': cascadeId});
      if (!isCurrent()) return;
      _state.streamedSummaries.remove(cascadeId);
      _state.conversationCache.remove(cascadeId);
      _state.sessionCloudConversations.remove(cascadeId);
      _state.trajectoryIdsByCascadeId.remove(cascadeId);
      _state.unresolvedTrajectoryIds.remove(cascadeId);
      _state.hiddenConversationIds.remove(cascadeId);
      _state.failedHistoryLoads.remove(cascadeId);
      _state.clearInteractionsFor(cascadeId);
      _queue.messageQueues.remove(cascadeId);
      _queue.knownSteps.remove(cascadeId);
      _queue.agentStateEpochs.remove(cascadeId);
      _queue.clearConversationTracking(cascadeId);
      _state.conversationRunStates.remove(cascadeId);
      _state.inferredNotFullyIdleRunIds.remove(cascadeId);
      _state.clearConversationModelState(cascadeId);
      _clearDraft(cascadeId);
      _clearDraft(cascadeId, split: true);
      _drafts.createdConversations.removeWhere(
        (_, target) => target.cascadeId == cascadeId,
      );
      _state.sideQuestionEntries.removeWhere((q) => q.cascadeId == cascadeId);
      _state.sideQuestionParentIds.remove(cascadeId);
      _state.sideQuestionForkStepCounts.remove(cascadeId);
      _state.conversations = _state.conversations
          .where((c) => c.cascadeId != cascadeId)
          .toList();
      if (_state.splitCascadeId == cascadeId) _closeSplitConversation();
      if (_state.activeCascadeId == cascadeId) {
        _callStartNewDraft(preserveDraft: true);
        _state.conversationCache.remove(cascadeId);
      }
      _notify({ChangeSlice.sidebar, ChangeSlice.conversation});
      if (isCurrent()) await _refreshConversations();
    } catch (e) {
      if (!isCurrent()) return;
      _session.lastError = e.toString();
      _notify({});
    }
  }

  Future<void> forkActiveConversation() async {
    final id = _state.activeCascadeId;
    if (id == null) return;
    await _callForkConversation(id);
  }

  Future<void> forkConversation(String cascadeId) async {
    if (!_session.serverStatus.isRunning) return;
    if (_state.isCloudConversation(cascadeId)) {
      _session.lastError = 'Forking is not supported in Cloud conversations.';
      _notify({});
      return;
    }
    final context = _session.serverContext;
    final selection = _state.activeSelectionRevision;
    final account = _state.conversationAccountRevision;
    try {
      final resp = await _rpc('ForkConversation', {'cascadeId': cascadeId});
      final newId =
          resp['cascadeId']?.toString() ?? resp['newCascadeId']?.toString();
      if (_session.disposed ||
          context != _session.serverContext ||
          _state.conversationAccountRevision != account) {
        return;
      }
      await _refreshConversations();
      if (!_session.disposed &&
          context == _session.serverContext &&
          _state.activeSelectionRevision == selection &&
          newId != null &&
          newId.isNotEmpty) {
        _state.seedConversationModel(newId, null, sourceCascadeId: cascadeId);
        await _callSelectConversation(newId);
      }
    } catch (e) {
      if (_session.disposed ||
          context != _session.serverContext ||
          _state.conversationAccountRevision != account) {
        return;
      }
      _session.lastError = e.toString();
      _notify({});
    }
  }

  Future<String?> exportActiveMarkdown() async {
    final id = _state.activeCascadeId;
    if (id == null) return null;
    return _callExportConversationMarkdown(id);
  }

  Future<String?> exportConversationMarkdown(String cascadeId) async {
    if (!_session.serverStatus.isRunning) return null;
    final context = _session.serverContext;
    try {
      final resp = await _rpc('ConvertTrajectoryToMarkdown', {
        'cascadeId': cascadeId,
      });
      if (_session.disposed || context != _session.serverContext) return null;
      return resp['markdown']?.toString();
    } catch (e) {
      if (_session.disposed || context != _session.serverContext) return null;
      _session.lastError = e.toString();
      _notify({});
      return null;
    }
  }

  Future<String> _resolveTrajectoryId(String cascadeId, int context) async {
    final cached = _state.knownTrajectoryIdFor(cascadeId);
    if (cached != null) return cached;
    if (_state.isTrajectoryIdUnresolved(cascadeId, context)) {
      return cascadeId;
    }
    var lookupFailed = false;
    try {
      final resp = await _rpc(
        'GetCascadeTrajectory',
        {'cascadeId': cascadeId},
        kLanguageServerService,
        const Duration(seconds: 5),
      );
      if (_session.disposed || context != _session.serverContext) {
        return cascadeId;
      }
      final resolved = extractTrajectoryId(resp);
      if (resolved != null) {
        _state.recordTrajectoryId(cascadeId, resolved);
        return resolved;
      }
    } catch (e) {
      lookupFailed = true;
      _reportCaught('TRAJECTORY_ID', e, null, 'DEBUG');
    }
    if (_session.disposed || context != _session.serverContext) {
      return cascadeId;
    }
    try {
      final resp = await _rpc(
        'GetAllCascadeTrajectories',
        const {'excludeSubtrajectories': true},
        kLanguageServerService,
        const Duration(seconds: 5),
      );
      if (_session.disposed || context != _session.serverContext) {
        return cascadeId;
      }
      final summaries = resp['trajectorySummaries'];
      if (summaries is Map) {
        final resolved = extractTrajectoryId(summaries[cascadeId]);
        if (resolved != null) {
          _state.recordTrajectoryId(cascadeId, resolved);
          return resolved;
        }
      }
    } catch (e) {
      lookupFailed = true;
      _reportCaught('TRAJECTORY_ID', e, null, 'DEBUG');
    }
    if (!lookupFailed &&
        !_session.disposed &&
        context == _session.serverContext) {
      _state.markTrajectoryIdUnresolved(cascadeId, context);
    }
    return cascadeId;
  }

  Future<void> checkExpiredAnsweredInteractions() async {
    if (_session.disposed || !_session.serverStatus.isRunning) return;
    final now = _interactionNow();
    final context = _session.serverContext;
    final expired = [
      for (final entry in _state.answeredInteractions.entries)
        if (now.difference(entry.value.answeredAt) >= _interactionAnswerTimeout)
          (
            cascadeId: entry.key.$1,
            stepIndex: entry.key.$2,
            generation: entry.value.generation,
            answeredAt: entry.value.answeredAt,
          ),
    ];
    for (final item in expired) {
      await _handleInteractionAnswerTimeout(
        item.cascadeId,
        item.stepIndex,
        item.generation,
        item.answeredAt,
        context,
      );
    }
  }

  Future<void> _handleInteractionAnswerTimeout(
    String cascadeId,
    int stepIndex,
    int expectedGeneration,
    DateTime expectedAnsweredAt,
    int context,
  ) async {
    if (_session.disposed || context != _session.serverContext) return;
    final key = (cascadeId, stepIndex);
    final current = _state.answeredInteractions[key];
    if (current == null ||
        current.generation != expectedGeneration ||
        current.answeredAt != expectedAnsweredAt) {
      return;
    }
    if (_session.serverStatus.isRunning) {
      final refreshes = <Future<void>>[
        if (_state.activeCascadeId == cascadeId)
          _trajectory.syncActiveTrajectory(cascadeId, force: true),
        if (_state.splitCascadeId == cascadeId)
          _trajectory.syncSplitTrajectory(cascadeId),
      ];
      if (refreshes.isNotEmpty) {
        await Future.wait(refreshes);
      }
    }
    if (_session.disposed || context != _session.serverContext) return;
    final expired = _state.expireAnsweredInteraction(
      cascadeId,
      stepIndex,
      expectedGeneration: expectedGeneration,
      expectedAnsweredAt: expectedAnsweredAt,
    );
    if (expired) {
      _notify(_state.conversationSlicesFor(cascadeId));
    }
  }

  Future<void> respondToInteraction({
    required int stepIndex,
    required Map<String, dynamic> interactionPayload,
    String? cascadeId,
  }) async {
    final id = cascadeId ?? _state.activeCascadeId;
    if (id == null || !_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    final pendingKey = (id, stepIndex);
    final token = _state.beginPendingInteraction(id, stepIndex);
    if (token == null) return;
    final track = _state.ensureInteractionTrack(id, stepIndex);
    final startGeneration = track.generation;
    final startRequestKey = track.activeRequestKey;
    _notify(_state.conversationSlicesFor(id));
    try {
      final trajectoryId = await _resolveTrajectoryId(id, context);
      if (_session.disposed ||
          context != _session.serverContext ||
          !_state.isPendingInteractionCurrent(id, stepIndex, token)) {
        return;
      }
      await _rpc('HandleCascadeUserInteraction', {
        'cascadeId': id,
        'interaction': {
          'trajectoryId': trajectoryId,
          'stepIndex': stepIndex,
          ...interactionPayload,
        },
      });
      if (_session.disposed || context != _session.serverContext) return;
      if (!_state.endPendingInteraction(id, stepIndex, token)) return;
      final currentTrack = _state.interactionTracks[pendingKey];
      final stillCurrent =
          currentTrack != null &&
          currentTrack.generation == startGeneration &&
          !currentTrack.terminal;
      if (stillCurrent) {
        final answeredAt = _interactionNow();
        final timer = Timer(
          _interactionAnswerTimeout,
          () => unawaited(
            _handleInteractionAnswerTimeout(
              id,
              stepIndex,
              startGeneration,
              answeredAt,
              context,
            ),
          ),
        );
        _state.markInteractionAnswered(
          id,
          stepIndex,
          answeredAt: answeredAt,
          generation: startGeneration,
          requestKey: startRequestKey,
          timer: timer,
        );
      }
      _notify(_state.conversationSlicesFor(id));
    } catch (e, st) {
      final keys = interactionPayload.keys.join(',');
      _reportCaught(
        'INTERACTION',
        'cascadeId=$id stepIndex=$stepIndex keys=[$keys]: $e',
        st,
        'ERROR',
      );
      if (_session.disposed || context != _session.serverContext) return;
      if (!_state.endPendingInteraction(id, stepIndex, token)) return;
      _session.lastError = 'Failed to submit response: $e';
      _notify(
        {ChangeSlice.server, ..._state.conversationSlicesFor(id)},
        shellVisible: true,
      );
    } finally {
      if (!_session.disposed && context == _session.serverContext) {
        final removed = _state.endPendingInteraction(id, stepIndex, token);
        if (removed) {
          _notify(_state.conversationSlicesFor(id));
        }
      }
    }
  }

  static const int _maxBackgroundLogBytes = 512 * 1024;

  static String _decodeTailBytes(List<int> bytes) {
    final tail = bytes.length > _maxBackgroundLogBytes
        ? bytes.sublist(bytes.length - _maxBackgroundLogBytes)
        : bytes;
    return utf8.decode(tail, allowMalformed: true);
  }

  /// Reads the latest log output for [task], choosing the local filesystem
  /// asynchronously for local sessions or `ReadFile` RPC for SSH/Cloud sessions
  /// (decoding Base64 `content` and preserving plain `text`), capped to the
  /// trailing 512 KiB, then falling back to step / inline output.
  Future<String> readBackgroundTaskOutput(BackgroundTaskItem task) async {
    final uri = task.logUri.trim();
    final isRemoteContext =
        _session.activeRemoteId != null ||
        _state.activeIsCloud ||
        (uri.isNotEmpty &&
            uri.contains('://') &&
            !uri.toLowerCase().startsWith('file:'));

    if (!isRemoteContext) {
      final localPath = task.localLogPath;
      if (localPath != null && localPath.isNotEmpty) {
        try {
          final file = File(localPath);
          if (await file.exists()) {
            final raf = await file.open(mode: FileMode.read);
            try {
              final len = await raf.length();
              final toRead = len > _maxBackgroundLogBytes
                  ? _maxBackgroundLogBytes
                  : len;
              if (len > _maxBackgroundLogBytes) {
                await raf.setPosition(len - _maxBackgroundLogBytes);
              }
              final bytes = await raf.read(toRead);
              return utf8.decode(bytes, allowMalformed: true);
            } finally {
              await raf.close();
            }
          }
        } catch (e) {
          _reportCaught('BG_TASK_LOG', e, null, 'DEBUG');
        }
      }
    }

    if (uri.isNotEmpty && _session.serverStatus.isRunning) {
      try {
        final cloudId =
            _state.activeIsCloud &&
                _state.activeCascadeId != null &&
                _state.activeCascadeId!.isNotEmpty
            ? _state.activeCascadeId
            : null;
        final resp = await _rpc('ReadFile', {
          'uri': uri,
          'userInitiated': true,
          'conversationId': ?cloudId,
        });
        final rawContent = resp['content'];
        if (rawContent is String && rawContent.isNotEmpty) {
          List<int> bytes;
          try {
            bytes = base64.decode(rawContent);
          } on FormatException {
            bytes = utf8.encode(rawContent);
          }
          return _decodeTailBytes(bytes);
        }
        final rawText = resp['text'];
        if (rawText is String && rawText.isNotEmpty) {
          final encoded = utf8.encode(rawText);
          if (encoded.length <= _maxBackgroundLogBytes) {
            return rawText;
          }
          return _decodeTailBytes(encoded);
        }
      } catch (e) {
        _reportCaught('BG_TASK_LOG', e, null, 'DEBUG');
      }
    }

    if (task.stepIndex >= 0) {
      final step = _state.activeStepsByIndex[task.stepIndex];
      if (step != null && step.codeOrOutput.isNotEmpty) {
        return step.codeOrOutput;
      }
    }
    return task.inlineOutput;
  }

}
