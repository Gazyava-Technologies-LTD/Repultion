part of '../chat.dart';

extension ChatControllerExtendedRpcs on ChatController {
  Future<void> refreshActiveDiffs() async {
    final id = _state.activeCascadeId;
    if (id == null || !_session.serverStatus.isRunning) return;
    final context = _session.serverContext;
    try {
      final request = ++_state.diffRequest;
      final resp = await _rpc('GetTrajectoryFileDiffs', {'conversationId': id});
      if (_session.disposed ||
          context != _session.serverContext ||
          _state.activeCascadeId != id ||
          request != _state.diffRequest) {
        return;
      }
      final raw = resp['diffs'] as List<dynamic>? ?? const [];
      final nextDiffs = raw
          .whereType<Map<String, dynamic>>()
          .map(FileDiffItem.fromJson)
          .where((d) => !d.isNoop)
          .toList();
      final prevDiffs = _state.activeDiffs;
      var sameDiffs = prevDiffs.length == nextDiffs.length;
      if (sameDiffs) {
        for (var i = 0; i < nextDiffs.length; i++) {
          final a = prevDiffs[i];
          final b = nextDiffs[i];
          if (a.uri != b.uri ||
              a.isNewFile != b.isNewFile ||
              a.originalContent != b.originalContent ||
              a.modifiedContent != b.modifiedContent) {
            sameDiffs = false;
            break;
          }
        }
      }
      _state.activeDiffs = nextDiffs;
      if (!sameDiffs) {
        _notify({ChangeSlice.workspace});
      }
    } catch (e) {
      _reportCaught('DIFFS', e);
    }
  }

  /// Fetches server-computed per-turn diffs via `GetTurnDiff`.
  Future<TurnDiffResult?> getTurnDiff(
    int stepIndex, {
    String? cascadeId,
    bool statsOnly = false,
    List<String>? fileUris,
  }) async {
    final id = cascadeId ?? _state.activeCascadeId;
    if (id == null || id.isEmpty || !_session.serverStatus.isRunning) {
      return null;
    }
    try {
      final resp = await _rpc('GetTurnDiff', {
        'conversationId': id,
        'stepIndex': stepIndex,
        'statsOnly': statsOnly,
        if (fileUris != null && fileUris.isNotEmpty) 'fileUris': fileUris,
      });
      return TurnDiffResult.fromJson(resp);
    } catch (e) {
      _reportCaught('TURN_DIFF', e, null, 'DEBUG');
      return null;
    }
  }

  /// Resolves an active Battle Mode / Best-of-N session via `EndBattleMode`.
  Future<bool> endBattleMode({
    required String sourceConversationId,
    String winnerConversationId = '',
    String endType = 'BATTLE_END_TYPE_WINNER',
    String mergeStrategy = 'MERGE_STRATEGY_SAFE_MERGE',
    bool forceStopRunning = true,
  }) async {
    if (sourceConversationId.isEmpty || !_session.serverStatus.isRunning) {
      return false;
    }
    try {
      await _rpc('EndBattleMode', {
        'sourceConversationId': sourceConversationId,
        'winnerConversationId': winnerConversationId,
        'endType': endType,
        'mergeStrategy': mergeStrategy,
        'forceStopRunning': forceStopRunning,
      });
      if (_session.disposed) return true;
      unawaited(_history.refreshConversations());
      unawaited(refreshActiveDiffs());
      _notify({ChangeSlice.mainConversation, ChangeSlice.sidebar});
      return true;
    } catch (e) {
      if (!_session.disposed) {
        _session.lastError = 'EndBattleMode failed: $e';
        _notify({});
      }
      return false;
    }
  }

  /// Eliminates one arm from an active Battle Mode session via
  /// `EliminateBattleModeArm`.
  Future<BattleModeInfo?> eliminateBattleModeArm({
    required String sourceConversationId,
    required String eliminatedConversationId,
  }) async {
    if (sourceConversationId.isEmpty ||
        eliminatedConversationId.isEmpty ||
        !_session.serverStatus.isRunning) {
      return null;
    }
    try {
      final resp = await _rpc('EliminateBattleModeArm', {
        'sourceConversationId': sourceConversationId,
        'eliminatedConversationId': eliminatedConversationId,
      });
      final updated = BattleModeInfo.fromJson(
        resp['battleModeInfo'] ?? resp['battle_mode_info'],
      );
      if (!_session.disposed) {
        unawaited(_history.refreshConversations());
        _notify({ChangeSlice.mainConversation, ChangeSlice.sidebar});
      }
      return updated;
    } catch (e) {
      if (!_session.disposed) {
        _session.lastError = 'EliminateBattleModeArm failed: $e';
        _notify({});
      }
      return null;
    }
  }

  /// Computes changed files between a Battle Mode arm worktree and its parent
  /// workspace via `GetBattleWorktreeDiff`.
  Future<List<VcsChangeItem>> getBattleWorktreeDiff({
    required String armWorkspaceUri,
    required String parentWorkspaceUri,
  }) async {
    if (armWorkspaceUri.isEmpty ||
        parentWorkspaceUri.isEmpty ||
        !_session.serverStatus.isRunning) {
      return const [];
    }
    try {
      final resp = await _rpc('GetBattleWorktreeDiff', {
        'armWorkspaceUri': armWorkspaceUri,
        'parentWorkspaceUri': parentWorkspaceUri,
      });
      final raw =
          (resp['fileChanges'] ?? resp['file_changes']) as List<dynamic>? ??
          const [];
      return raw
          .whereType<Map<String, dynamic>>()
          .map(VcsChangeItem.fromJson)
          .toList(growable: false);
    } catch (e) {
      _reportCaught('BATTLE_WORKTREE_DIFF', e, null, 'DEBUG');
      return const [];
    }
  }

  /// Imports a Firebase Studio / signed project archive via
  /// `ImportProjectFromUrl`.
  Future<ImportedProjectResult?> importProjectFromUrl({
    required String blobId,
    required String signature,
    String gcpGroupName = '',
  }) async {
    final trimmedBlob = blobId.trim();
    final trimmedSig = signature.trim();
    if (trimmedBlob.isEmpty ||
        trimmedSig.isEmpty ||
        !_session.serverStatus.isRunning) {
      return null;
    }
    try {
      final resp = await _rpc('ImportProjectFromUrl', {
        'blobId': trimmedBlob,
        'signature': trimmedSig,
        if (gcpGroupName.trim().isNotEmpty)
          'gcpGroupName': gcpGroupName.trim(),
      });
      final imported = ImportedProjectResult.fromJson(resp);
      if (!_session.disposed) {
        unawaited(_history.refreshConversations());
      }
      return imported;
    } catch (e) {
      if (!_session.disposed) {
        _session.lastError = 'ImportProjectFromUrl failed: $e';
        _notify({});
      }
      return null;
    }
  }

  /// Creates a shareable link for a trajectory via `CreateTrajectoryShare`.
  Future<String?> createTrajectoryShare(
    String cascadeId, {
    String? shareStatus,
  }) async {
    final id = cascadeId.trim();
    if (id.isEmpty || !_session.serverStatus.isRunning) return null;
    try {
      final resp = await _rpc('CreateTrajectoryShare', {
        'cascadeId': id,
        'shareStatus': ?shareStatus,
      });
      final url = (resp['url'] ?? '').toString().trim();
      return url.isEmpty ? null : url;
    } catch (e) {
      if (!_session.disposed) {
        _session.lastError = 'CreateTrajectoryShare failed: $e';
        _notify({});
      }
      return null;
    }
  }

  /// Loads a shared trajectory by path/URL via `LoadSharedTrajectory`.
  Future<String?> loadSharedTrajectory(
    String path, {
    bool openAfterLoad = true,
  }) async {
    final trimmed = path.trim();
    if (trimmed.isEmpty || !_session.serverStatus.isRunning) return null;
    try {
      final resp = await _rpc('LoadSharedTrajectory', {'path': trimmed});
      final id = (resp['cascadeId'] ?? resp['cascade_id'] ?? '')
          .toString()
          .trim();
      if (id.isEmpty) return null;
      if (openAfterLoad && !_session.disposed) {
        await selectConversation(id);
      }
      return id;
    } catch (e) {
      if (!_session.disposed) {
        _session.lastError = 'LoadSharedTrajectory failed: $e';
        _notify({});
      }
      return null;
    }
  }

  /// Requests a server-suggested follow-up user prompt via `GetSuggestedUserInput`.
  Future<SuggestedUserInput?> getSuggestedUserInput({String? cascadeId}) async {
    final id = (cascadeId ?? _state.activeCascadeId)?.trim();
    if (id == null || id.isEmpty || !_session.serverStatus.isRunning) {
      return null;
    }
    try {
      final resp = await _rpc('GetSuggestedUserInput', {'cascadeId': id});
      final parsed = SuggestedUserInput.fromJson(id, resp);
      return parsed.isEmpty ? null : parsed;
    } catch (e) {
      _reportCaught('SUGGESTED_USER_INPUT', e, null, 'DEBUG');
      return null;
    }
  }

  /// Requests an inline ghost completion via `GetInputCompletion`.
  Future<InputCompletionResult?> getInputCompletion({
    required String content,
    required int cursor,
    String? cascadeId,
    String? completionId,
  }) async {
    if (!_session.serverStatus.isRunning || content.isEmpty) return null;
    final cid = (completionId != null && completionId.trim().isNotEmpty)
        ? completionId.trim()
        : 'cmp_${DateTime.now().microsecondsSinceEpoch}';
    final targetCascade = (cascadeId ?? _state.activeCascadeId ?? '').trim();
    try {
      final resp = await _rpc('GetInputCompletion', {
        'completionId': cid,
        'cascadeId': targetCascade,
        'content': content,
        'cursor': cursor.clamp(0, content.length),
      });
      final parsed = InputCompletionResult.fromJson(
        resp,
        fallbackCompletionId: cid,
      );
      return parsed.isEmpty ? null : parsed;
    } catch (e) {
      _reportCaught('INPUT_COMPLETION', e, null, 'DEBUG');
      return null;
    }
  }

  /// Reports accept (`1`), reject (`2`), or cancel (`3`) feedback for an inline
  /// completion via `SendInputCompletionFeedback`.
  Future<void> sendInputCompletionFeedback({
    required String completionId,
    required int feedback,
    int durationMs = 0,
    String outputTextId = '',
  }) async {
    final cid = completionId.trim();
    if (cid.isEmpty || !_session.serverStatus.isRunning) return;
    try {
      await _rpc('SendInputCompletionFeedback', {
        'completionId': cid,
        'feedback': feedback,
        'durationMs': durationMs < 0 ? 0 : durationMs,
        if (outputTextId.isNotEmpty) 'outputTextId': outputTextId,
      });
    } catch (e) {
      _reportCaught('INPUT_COMPLETION_FEEDBACK', e, null, 'DEBUG');
    }
  }


  List<ConversationChapter> chaptersForConversation(String? cascadeId) {
    final id = cascadeId?.trim();
    if (id == null || id.isEmpty) return const [];
    return _chaptersByCascadeId[id] ?? const [];
  }

  /// Fetches chapter titles for turn ranges via `GetChapterTitles`.
  Future<List<ConversationChapter>> getChapterTitles(
    List<({int startStepIndex, int endStepIndexExclusive})> ranges, {
    String? cascadeId,
  }) async {
    final id = (cascadeId ?? _state.activeCascadeId)?.trim();
    if (id == null ||
        id.isEmpty ||
        ranges.isEmpty ||
        !_session.serverStatus.isRunning) {
      return const [];
    }
    final context = _session.serverContext;
    try {
      final resp = await _rpc('GetChapterTitles', {
        'cascadeId': id,
        'ranges': [
          for (final r in ranges)
            {
              'startStepIndex': r.startStepIndex,
              'endStepIndexExclusive': r.endStepIndexExclusive,
            },
        ],
      });
      if (_session.disposed || context != _session.serverContext) {
        return const [];
      }
      final raw =
          (resp['chapters'] ?? resp['chapterTitles']) as List<dynamic>? ??
          const [];
      final parsed = List<ConversationChapter>.unmodifiable(
        raw
            .whereType<Map<String, dynamic>>()
            .map(ConversationChapter.fromJson)
            .where((c) => c.title.isNotEmpty),
      );
      _chaptersByCascadeId[id] = parsed;
      _notify(_state.conversationSlicesFor(id));
      return parsed;
    } catch (e) {
      _reportCaught('GET_CHAPTER_TITLES', e, null, 'DEBUG');
      return const [];
    }
  }

  /// Fetches condensed turn summaries via `GetTrajectoryTurns`.
  Future<List<TrajectoryTurnSummary>> getTrajectoryTurns({
    List<int> stepIndices = const [],
    String? cascadeId,
  }) async {
    final id = (cascadeId ?? _state.activeCascadeId)?.trim();
    if (id == null || id.isEmpty || !_session.serverStatus.isRunning) {
      return const [];
    }
    try {
      final resp = await _rpc('GetTrajectoryTurns', {
        'cascadeId': id,
        'stepIndices': stepIndices,
        'trajectoryVerbosity': 'CLIENT_TRAJECTORY_VERBOSITY_PROD_UI',
      });
      final raw = resp['turns'] as List<dynamic>? ?? const [];
      return List<TrajectoryTurnSummary>.unmodifiable(
        raw
            .whereType<Map<String, dynamic>>()
            .map(TrajectoryTurnSummary.fromJson),
      );
    } catch (e) {
      _reportCaught('GET_TRAJECTORY_TURNS', e, null, 'DEBUG');
      return const [];
    }
  }

  /// Sends a direct message to another agent/worker via `SendAgentMessage`.
  Future<bool> sendAgentMessage({
    required String recipient,
    required String content,
    String? senderId,
    String displayTitle = '',
    Map<String, dynamic>? sourceMetadata,
  }) async {
    final target = recipient.trim();
    final body = content.trim();
    if (target.isEmpty || body.isEmpty || !_session.serverStatus.isRunning) {
      return false;
    }
    try {
      await _rpc('SendAgentMessage', {
        'content': body,
        'recipient': target,
        'senderId': (senderId ?? _state.activeCascadeId ?? '').trim(),
        if (displayTitle.trim().isNotEmpty) 'displayTitle': displayTitle.trim(),
        'sourceMetadata': ?sourceMetadata,
      });
      return true;
    } catch (e) {
      _reportCaught('SEND_AGENT_MESSAGE', e);
      return false;
    }
  }

  /// Cancels an active turn for a remote/background agent via `CancelAgentTurn`.
  Future<bool> cancelAgentTurn({
    required String agentId,
    required String sessionId,
    String threadId = '',
    String? queueAction,
  }) async {
    final aid = agentId.trim();
    final sid = sessionId.trim();
    if (aid.isEmpty || sid.isEmpty || !_session.serverStatus.isRunning) {
      return false;
    }
    try {
      await _rpc('CancelAgentTurn', {
        'agentId': aid,
        'target': {'sessionId': sid},
        'threadId': threadId.trim(),
        'queueAction': ?queueAction,
        'backend': 2,
      });
      return true;
    } catch (e) {
      _reportCaught('CANCEL_AGENT_TURN', e);
      return false;
    }
  }

  /// Deletes an agent message via `DeleteAgentMessage`.
  Future<bool> deleteAgentMessage({
    required String conversationId,
    required String messageId,
  }) async {
    final cid = conversationId.trim();
    final mid = messageId.trim();
    if (cid.isEmpty || mid.isEmpty || !_session.serverStatus.isRunning) {
      return false;
    }
    try {
      await _rpc('DeleteAgentMessage', {
        'conversationId': cid,
        'messageId': mid,
      });
      return true;
    } catch (e) {
      _reportCaught('DELETE_AGENT_MESSAGE', e);
      return false;
    }
  }

  /// Fetches the diff for a specific code-action step via `GetCodeActionDiff`.
  Future<FileDiffItem?> getCodeActionDiff(
    int stepIndex, {
    String? cascadeId,
  }) async {
    final id = (cascadeId ?? _state.activeCascadeId)?.trim();
    if (id == null ||
        id.isEmpty ||
        stepIndex < 0 ||
        !_session.serverStatus.isRunning) {
      return null;
    }
    try {
      final resp = await _rpc('GetCodeActionDiff', {
        'cascadeId': id,
        'stepIndex': stepIndex,
      });
      final rawDiff =
          (resp['diff'] ?? resp['fileDiff'] ?? resp) as Map<String, dynamic>?;
      if (rawDiff == null) return null;
      final item = FileDiffItem.fromJson(rawDiff);
      return item.uri.isEmpty &&
              item.originalContent.isEmpty &&
              item.modifiedContent.isEmpty
          ? null
          : item;
    } catch (e) {
      _reportCaught('GET_CODE_ACTION_DIFF', e, null, 'DEBUG');
      return null;
    }
  }

  /// Hydrates running background tasks from the server via `ListBackgroundTasks`.
  Future<List<BackgroundTaskItem>> refreshBackgroundTasks({
    String? cascadeId,
  }) async {
    if (!_session.serverStatus.isRunning) return const [];
    final context = _session.serverContext;
    final targetId = (cascadeId ?? _state.activeCascadeId)?.trim();
    try {
      final resp = await _rpc('ListBackgroundTasks', {
        if (targetId != null && targetId.isNotEmpty) 'cascadeId': targetId,
      });
      if (_session.disposed || context != _session.serverContext) {
        return const [];
      }
      final raw =
          (resp['tasks'] ?? resp['backgroundTasks'] ?? resp['background_tasks'])
              as List<dynamic>? ??
          const [];
      final parsed = List<BackgroundTaskItem>.unmodifiable(
        raw
            .whereType<Map<String, dynamic>>()
            .map(BackgroundTaskItem.fromRunningProto),
      );
      if (parsed.isNotEmpty &&
          (targetId == null ||
              targetId.isEmpty ||
              targetId == _state.activeCascadeId)) {
        _state.activeBackgroundTasksRaw = parsed;
        _state.activeHasLiveBackgroundTasksUpdate = true;
        _notify({ChangeSlice.mainConversation, ChangeSlice.conversation});
      }
      return parsed;
    } catch (e) {
      _reportCaught('LIST_BACKGROUND_TASKS', e, null, 'DEBUG');
      return const [];
    }
  }

  /// Persists media bytes or URI as a server artifact via `SaveMediaAsArtifact`.
  Future<String?> saveMediaAsArtifact({
    required String mimeType,
    String inlineDataBase64 = '',
    String uri = '',
    String description = '',
  }) async {
    if (!_session.serverStatus.isRunning) return null;
    if (inlineDataBase64.trim().isEmpty && uri.trim().isEmpty) return null;
    try {
      final resp = await _rpc('SaveMediaAsArtifact', {
        'media': {
          'mimeType': mimeType.trim().isNotEmpty
              ? mimeType.trim()
              : 'image/png',
          if (inlineDataBase64.trim().isNotEmpty)
            'inlineData': inlineDataBase64.trim(),
          if (uri.trim().isNotEmpty) 'uri': uri.trim(),
          if (description.trim().isNotEmpty) 'description': description.trim(),
        },
      });
      final savedUri = (resp['uri'] ?? resp['artifactUri'] ?? '')
          .toString()
          .trim();
      return savedUri.isEmpty ? null : savedUri;
    } catch (e) {
      _reportCaught('SAVE_MEDIA_ARTIFACT', e);
      return null;
    }
  }

  /// Removes a server media artifact via `DeleteMediaArtifact`.
  Future<bool> deleteMediaArtifact(String uri) async {
    final target = uri.trim();
    if (target.isEmpty || !_session.serverStatus.isRunning) return false;
    try {
      final resp = await _rpc('DeleteMediaArtifact', {'uri': target});
      final err =
          (resp['errorMessage'] ?? resp['error_message'] ?? '')
              .toString()
              .trim();
      return resp['success'] != false && err.isEmpty;
    } catch (e) {
      _reportCaught('DELETE_MEDIA_ARTIFACT', e);
      return false;
    }
  }

}
