part of '../chat.dart';

extension ChatControllerActions on ChatController {
  Future<List<RevertFilePreview>> getRevertPreview(int stepIndex) async {
    final id = _state.activeCascadeId;
    if (id == null || !_session.serverStatus.isRunning || stepIndex < 0) {
      return const [];
    }
    final context = _session.serverContext;
    try {
      final resp = await _rpc('GetRevertPreview', {
        'cascadeId': id,
        'stepIndex': stepIndex,
      });
      if (_session.disposed || context != _session.serverContext) {
        return const [];
      }
      final raw =
          (resp['codeEditPreviews'] ?? resp['code_edit_previews'])
              as List<dynamic>? ??
          const [];
      return raw
          .whereType<Map<String, dynamic>>()
          .map(RevertFilePreview.fromJson)
          .nonNulls
          .toList();
    } catch (e) {
      _reportCaught('REVERT_PREVIEW', e, null, 'DEBUG');
      return const [];
    }
  }

  Future<bool> revertToStep(
    int stepIndex, {
    bool conversationOnly = false,
  }) async {
    final id = _state.activeCascadeId;
    if (id == null || !_session.serverStatus.isRunning || stepIndex < 0) {
      return false;
    }
    final context = _session.serverContext;
    final selection = _state.activeSelectionRevision;
    try {
      await _rpc('RevertToCascadeStep', {
        'cascadeId': id,
        'stepIndex': stepIndex,
        'conversationOnly': conversationOnly,
      });
      if (_session.disposed ||
          context != _session.serverContext ||
          _state.activeSelectionRevision != selection) {
        return false;
      }
      _state.clearInteractionsFor(id, fromStepIndex: stepIndex);
      _state.conversationCache.remove(id);
      _state.resetSummaryStepCount(id, 0);
      _queue.knownSteps.remove(id);
      final reloads = <Future<void>>[
        selectConversation(id, forceReload: true),
      ];
      if (_state.splitCascadeId == id) {
        reloads.add(
          _openSplitConversation(
            id,
            isSideQuestion: _state.splitIsSideQuestion,
          ),
        );
      }
      await Future.wait(reloads);
      final ok =
          !_session.disposed &&
          context == _session.serverContext &&
          _state.activeSelectionRevision == selection + 1;
      if (ok) {
        final reloadedCount = _state.activeStepsByIndex.isEmpty
            ? 0
            : _state.activeStepsByIndex.keys.last + 1;
        _state.resetSummaryStepCount(id, reloadedCount);
        if (reloadedCount == 0 && !_state.failedHistoryLoads.contains(id)) {
          _queue.markAuthoritativeEmpty(id);
        }
      }
      return ok;
    } catch (e) {
      if (_session.disposed ||
          context != _session.serverContext ||
          _state.activeSelectionRevision != selection) {
        return false;
      }
      _session.lastError = e.toString();
      _notify({});
      return false;
    }
  }

  Future<bool> editAndResendMessage({
    required String cascadeId,
    required int stepIndex,
    required String text,
    List<PendingAttachment> attachments = const [],
  }) async {
    final trimmed = text.trim();
    if (_session.disposed || cascadeId.isEmpty || stepIndex < 0) {
      return false;
    }
    final validAttachments = <PendingAttachment>[];
    var droppedAttachments = 0;
    for (final attachment in attachments) {
      if (attachment.hasSendableMedia) {
        validAttachments.add(attachment);
      } else {
        droppedAttachments++;
      }
    }
    if (droppedAttachments > 0) {
      _logDiag(
        'WARN',
        'EDIT_RESEND',
        'Dropped $droppedAttachments attachment(s) without inlineData or uri',
      );
    }
    if (trimmed.isEmpty && validAttachments.isEmpty) {
      return false;
    }
    final staged = List<PendingAttachment>.unmodifiable(validAttachments);
    final sourceKey = _drafts.draftKey(cascadeId);
    final sourceAccountId = sourceKey.$1;
    final sourceAccountRevision = _state.conversationAccountRevision;
    final sourceServerContext = _session.serverContext;

    bool sourceAccountExists() =>
        sourceAccountId == 'default' ||
        _session.settings.accounts.any((a) => a.id == sourceAccountId);

    void saveRecoveryDraft() {
      if (_session.disposed || !sourceAccountExists()) return;
      final existing = _drafts.draftTexts[sourceKey] ?? '';
      if (trimmed.isNotEmpty && existing != trimmed) {
        _drafts.writeDraftText(
          sourceKey,
          existing.isEmpty ? trimmed : '$trimmed\n$existing',
        );
      }
      if (staged.isNotEmpty) {
        final existingAtts = _drafts.draftAttachments[sourceKey] ?? const [];
        final merged = mergeUniqueAttachments(existingAtts, staged);
        if (merged.length != existingAtts.length) {
          _drafts.writeDraftAttachments(sourceKey, merged);
        }
      }
    }

    if (!_session.serverStatus.isRunning || _state.activeCascadeId != cascadeId) {
      saveRecoveryDraft();
      return false;
    }
    final reverted = await revertToStep(stepIndex, conversationOnly: true);
    if (!reverted ||
        _session.disposed ||
        !_session.serverStatus.isRunning ||
        _session.switchingProfile ||
        _state.conversationAccountRevision != sourceAccountRevision ||
        _session.serverContext != sourceServerContext ||
        _state.activeCascadeId != cascadeId) {
      saveRecoveryDraft();
      return false;
    }
    try {
      await _queue.sendMessage(trimmed, attachments: staged);
    } catch (e, st) {
      _reportCaught('EDIT_RESEND', e, st);
      saveRecoveryDraft();
      return false;
    }
    if (_session.disposed ||
        _state.conversationAccountRevision != sourceAccountRevision ||
        _session.serverContext != sourceServerContext) {
      return false;
    }
    final restoredText =
        trimmed.isNotEmpty && _drafts.draftTexts[sourceKey] == trimmed;
    final restoredAttachments =
        trimmed.isEmpty &&
        staged.isNotEmpty &&
        (_drafts.draftAttachments[sourceKey]?.isNotEmpty == true);
    if (restoredText || restoredAttachments) {
      return false;
    }
    final failedInQueue =
        _queue.messageQueues[cascadeId]?.messages.any(
          (m) =>
              m.error != null &&
              m.text == trimmed &&
              _attachmentsMatch(m.attachments, staged),
        ) ==
        true;
    return !failedInQueue;
  }

  static bool _attachmentsMatch(
    List<PendingAttachment> a,
    List<PendingAttachment> b,
  ) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      final dataA = a[i].base64Data.trim();
      final dataB = b[i].base64Data.trim();
      if (dataA != dataB) return false;
      if (dataA.isEmpty && a[i].effectiveUri != b[i].effectiveUri) {
        return false;
      }
      final pa = a[i].filePath;
      final pb = b[i].filePath;
      final normA = (pa != null && pa.isNotEmpty)
          ? normalizeAttachmentPath(pa)
          : null;
      final normB = (pb != null && pb.isNotEmpty)
          ? normalizeAttachmentPath(pb)
          : null;
      if (normA != normB) return false;
    }
    return true;
  }

  bool? feedbackForMessage(String messageId) =>
      _state.messageFeedback[messageId];

  Future<void> sendFeedback(String messageId, {required bool positive}) async {
    if (_session.disposed ||
        messageId.isEmpty ||
        !_session.serverStatus.isRunning) {
      return;
    }
    final context = _session.serverContext;
    final previous = _state.messageFeedback[messageId];
    if (previous == positive) return;
    _state.setMessageFeedback(messageId, positive);
    _notify({ChangeSlice.mainConversation});
    try {
      await _rpc('RecordChatFeedback', {
        'messageId': messageId,
        'feedback': positive
            ? 'CHAT_FEEDBACK_TYPE_ACCEPT'
            : 'CHAT_FEEDBACK_TYPE_REJECT',
      });
    } catch (e) {
      if (!_session.disposed &&
          context == _session.serverContext &&
          _state.messageFeedback[messageId] == positive) {
        _state.setMessageFeedback(messageId, previous);
        _notify({ChangeSlice.mainConversation});
      }
      _reportCaught('CHAT_FEEDBACK', e);
    }
  }

  Future<void> updateConversationAnnotations(
    String cascadeId, {
    String? title,
    bool? pinned,
    bool? starred,
    bool? archived,
  }) async {
    if (!_session.serverStatus.isRunning) return;
    final isCurrent = captureConversationContext();
    if (!isCurrent()) return;
    try {
      await _rpc('UpdateConversationAnnotations', {
        'cascadeId': cascadeId,
        'mergeAnnotations': true,
        'annotations': {
          'title': ?title,
          'pinned': ?pinned,
          'starred': ?starred,
          'archived': ?archived,
        },
      });
      if (!isCurrent()) return;
      await _refreshConversations();
    } catch (e) {
      if (!isCurrent()) return;
      _session.lastError = e.toString();
      _notify({});
    }
  }

  Future<void> submitAskQuestion(
    int stepIndex,
    List<Map<String, dynamic>> responses, {
    bool cancelled = false,
    String? cascadeId,
  }) async {
    await _callRespondToInteraction(
      cascadeId: cascadeId,
      stepIndex: stepIndex,
      interactionPayload: askQuestionDecision(responses, cancelled: cancelled),
    );
  }

  Future<void> submitElicitation(
    int stepIndex, {
    required String action,
    String? contentJson,
    String? cascadeId,
  }) async {
    await _callRespondToInteraction(
      cascadeId: cascadeId,
      stepIndex: stepIndex,
      interactionPayload: elicitationDecision(
        action: action,
        contentJson: contentJson,
      ),
    );
  }


  int _stepCountForCascade(String cascadeId) {
    if (cascadeId == _state.activeCascadeId) {
      return _state.activeStepsByIndex.length;
    }
    if (cascadeId == _state.splitCascadeId) {
      return _state.splitStepsByIndex.length;
    }
    return 0;
  }

  /// Approves a `RequestFeedback` artifact (e.g. an implementation plan) and
  /// tells the agent to proceed, matching Antigravity's `Proceed` action.
  /// Returns `true` when the approval succeeded (or the server already advanced
  /// the turn after an ambiguous timeout), and preserves `clientMessageId`
  /// across retries for the same artifact so retried clicks stay idempotent.
  Future<bool> approveArtifactFeedback({
    required String artifactUri,
    String artifactName = '',
    String? cascadeId,
  }) async {
    final id = cascadeId ?? _state.activeCascadeId;
    if (id == null || !_session.serverStatus.isRunning) return false;
    final trimmedUri = artifactUri.trim();
    final context = _session.serverContext;
    final pendingKey = '$id|$trimmedUri';
    final currentStepCount = _stepCountForCascade(id);
    final existingPending = _pendingProceedRequests[pendingKey];
    if (existingPending != null && existingPending.serverContext == context) {
      // If a previous click timed out after the server already accepted it,
      // the cascade will either be running or have progressed to new steps.
      if (!_state.stateFor(id).idle ||
          currentStepCount > existingPending.stepCountAtSend) {
        _pendingProceedRequests.remove(pendingKey);
        return true;
      }
    }
    final clientMessageId =
        (existingPending != null && existingPending.serverContext == context)
        ? existingPending.clientMessageId
        : 'proceed_${DateTime.now().microsecondsSinceEpoch}';
    _pendingProceedRequests[pendingKey] = (
      serverContext: context,
      clientMessageId: clientMessageId,
      stepCountAtSend: currentStepCount,
    );
    try {
      if (trimmedUri.isEmpty) {
        final label = artifactName.trim().isNotEmpty
            ? artifactName.trim()
            : 'the plan';
        await _rpc('SendUserCascadeMessage', {
          'cascadeId': id,
          'clientMessageId': clientMessageId,
          'items': [
            {'text': 'Looks good on $label — go ahead and proceed.'},
          ],
          'media': const <Map<String, dynamic>>[],
        });
      } else {
        await _rpc('SendUserCascadeMessage', {
          'cascadeId': id,
          'clientMessageId': clientMessageId,
          'items': const <Map<String, dynamic>>[],
          'media': const <Map<String, dynamic>>[],
          'artifactComments': [
            {
              'artifactUri': trimmedUri,
              'scope': {'fullFile': <String, dynamic>{}},
              'approvalStatus': 'ARTIFACT_APPROVAL_STATUS_APPROVED',
              'comment': '',
            },
          ],
        });
      }
      _pendingProceedRequests.remove(pendingKey);
      if (_session.disposed || context != _session.serverContext) return false;
      _notify({
        ..._state.conversationSlicesFor(id),
        ChangeSlice.sidebar,
      });
      _scheduleNextPoll();
      return true;
    } catch (e) {
      if (_session.disposed || context != _session.serverContext) {
        _pendingProceedRequests.remove(pendingKey);
        return false;
      }
      if (e is TimeoutException) {
        // Trigger an immediate sync so the UI observes whether the server
        // accepted the message despite the lost RPC reply.
        _scheduleNextPoll();
      }
      _session.lastError = e.toString();
      _notify({});
      return false;
    }
  }

  Future<void> cancelActiveCascade() async {
    final id = _state.activeCascadeId;
    if (id == null || !_session.serverStatus.isRunning) return;
    final hasRunningSubagents =
        _state.summaryFor(id)?.hasRunningSubagents == true;
    if (hasRunningSubagents) {
      await forceStopCascadeTree(cascadeId: id);
      return;
    }
    final addedCancel = _state.userCancelledCascadeIds.add(id);
    final context = _session.serverContext;
    try {
      await _rpc('CancelCascadeInvocation', {'cascadeId': id});
    } catch (e) {
      if (addedCancel) _state.userCancelledCascadeIds.remove(id);
      if (_session.disposed || context != _session.serverContext) return;
      _session.lastError = e.toString();
      _notify({});
    }
  }

  Future<List<String>> forceStopCascadeTree({String? cascadeId}) async {
    final id = (cascadeId ?? _state.activeCascadeId)?.trim();
    if (id == null || id.isEmpty || !_session.serverStatus.isRunning) {
      return const [];
    }
    final addedCancel = _state.userCancelledCascadeIds.add(id);
    final context = _session.serverContext;
    try {
      final resp = await _rpc('ForceStopCascadeTree', {'conversationId': id});
      if (_session.disposed || context != _session.serverContext) {
        return const [];
      }
      final raw =
          (resp['stoppedConversationIds'] ??
                  resp['stopped_conversation_ids'])
              as List<dynamic>? ??
          const [];
      return raw.map((e) => e.toString()).where((s) => s.isNotEmpty).toList();
    } catch (e) {
      if (e.toString().toLowerCase().contains('unimplemented')) {
        try {
          await _rpc('CancelCascadeInvocation', {'cascadeId': id});
          return [id];
        } catch (fallbackErr) {
          if (addedCancel) _state.userCancelledCascadeIds.remove(id);
          if (_session.disposed || context != _session.serverContext) {
            return const [];
          }
          _session.lastError = fallbackErr.toString();
          _notify({});
          return const [];
        }
      }
      if (addedCancel) _state.userCancelledCascadeIds.remove(id);
      if (_session.disposed || context != _session.serverContext) {
        return const [];
      }
      _session.lastError = e.toString();
      _notify({});
      return const [];
    }
  }

  Future<bool> stopBackgroundTask(BackgroundTaskItem task) async {
    final id = _state.activeCascadeId;
    if (id == null || !_session.serverStatus.isRunning) return false;
    final context = _session.serverContext;
    if (task.stepIndex < 0) {
      _session.lastError =
          'Cannot stop this task individually because it has no step index. Use "Stop all tasks" to stop the entire run.';
      _notify({});
      return false;
    }
    try {
      await _rpc('CancelCascadeSteps', {
        'cascadeId': id,
        'stepIndices': [task.stepIndex],
      });
      return true;
    } catch (e) {
      if (_session.disposed || context != _session.serverContext) return false;
      if (e.toString().toLowerCase().contains('unimplemented')) {
        _session.lastError =
            'This backend does not support stopping an individual task. Use "Stop all tasks" to stop the entire run.';
      } else {
        _session.lastError = e.toString();
      }
      _notify({});
      return false;
    }
  }

  Future<bool> stopAllBackgroundTasks() async {
    final id = _state.activeCascadeId;
    if (id == null || !_session.serverStatus.isRunning) return false;
    final addedCancel = _state.userCancelledCascadeIds.add(id);
    final context = _session.serverContext;
    try {
      await _rpc('CancelCascadeInvocation', {
        'cascadeId': id,
        'killBackgroundTasks': true,
      });
      return true;
    } catch (e) {
      if (addedCancel) _state.userCancelledCascadeIds.remove(id);
      if (_session.disposed || context != _session.serverContext) return false;
      _session.lastError = e.toString();
      _notify({});
      return false;
    }
  }

}
