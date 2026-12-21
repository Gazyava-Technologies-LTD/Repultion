import 'package:flutter/foundation.dart';

import '../models.dart';
import '../session.dart';
import 'state.dart';

class ChatDraftTarget {
  const ChatDraftTarget._(
    this._cascadeId,
    this.key,
    this.revision,
    this.accountRevision,
  );

  final String? _cascadeId;
  final (String profileId, String name) key;
  final int revision;
  final int accountRevision;
}

class ChatDrafts extends ChangeNotifier {
  ChatDrafts({
    required this._readActiveAccount,
    required this._state,
    required this._session,
    required this._notify,
    required this._readActiveCascadeId,
    required this._callSetDraftAttachments,
    required this._callCaptureChatDraft,
  });

  final AccountProfile Function() _readActiveAccount;
  final ConversationState _state;
  final ServerSession _session;
  final NotifyChanges _notify;
  final String? Function() _readActiveCascadeId;
  final void Function(String?, List<PendingAttachment>)
  _callSetDraftAttachments;
  final ChatDraftTarget Function() _callCaptureChatDraft;
  final Map<(String, String), String> draftTexts = {};
  final Map<(String, String), List<PendingAttachment>> draftAttachments = {};
  final Map<(String, String), int> draftRevisions = {};
  int newDraftRevision = 0;

  (String, String) draftKey(String? cascadeId, {bool split = false}) {
    final profileId = _readActiveAccount().id;
    if (cascadeId == null) {
      return (profileId, 'new/${_state.draftProject?.id ?? ''}');
    }
    return (profileId, split ? 'split/$cascadeId' : 'chat/$cascadeId');
  }

  Listenable get draftChanges => this;

  String getDraftText(String? cascadeId, {bool split = false}) =>
      draftTexts[draftKey(cascadeId, split: split)] ?? '';

  void setDraftText(String? cascadeId, String text, {bool split = false}) =>
      writeDraftText(draftKey(cascadeId, split: split), text);

  void writeDraftText((String, String) key, String text) {
    if (_session.disposed || (draftTexts[key] ?? '') == text) return;
    if (text.isEmpty) {
      draftTexts.remove(key);
    } else {
      draftTexts[key] = text;
    }
    notifyListeners();
    _notify({
      key.$2.startsWith('split/')
          ? ChangeSlice.splitConversation
          : ChangeSlice.mainConversation,
    });
  }

  List<PendingAttachment> getDraftAttachments(String? cascadeId) =>
      List<PendingAttachment>.from(
        draftAttachments[draftKey(cascadeId)] ?? const [],
      );

  void setDraftAttachments(String? cascadeId, List<PendingAttachment> items) =>
      writeDraftAttachments(draftKey(cascadeId), items);

  void writeDraftAttachments(
    (String, String) key,
    List<PendingAttachment> items,
  ) {
    if (_session.disposed ||
        listEquals(
          draftAttachments[key] ?? const <PendingAttachment>[],
          items,
        )) {
      return;
    }
    if (items.isEmpty) {
      draftAttachments.remove(key);
    } else {
      draftAttachments[key] = List.of(items);
    }
    notifyListeners();
    _notify({ChangeSlice.mainConversation});
  }

  void clearDraft(String? cascadeId, {bool split = false}) {
    if (_session.disposed) return;
    final key = draftKey(cascadeId, split: split);
    draftRevisions[key] = (draftRevisions[key] ?? 0) + 1;
    final text = draftTexts.remove(key);
    final attachments = split ? null : draftAttachments.remove(key);
    if (text != null || attachments != null) {
      notifyListeners();
      _notify({
        split ? ChangeSlice.splitConversation : ChangeSlice.mainConversation,
      });
    }
  }

  ChatDraftTarget captureChatDraft() {
    final id = _readActiveCascadeId();
    final key = draftKey(id);
    return ChatDraftTarget._(
      id,
      key,
      draftRevisions[key] ?? 0,
      _state.conversationAccountRevision,
    );
  }

  bool isCurrentDraft(ChatDraftTarget target) =>
      !_session.disposed &&
      _state.conversationAccountRevision == target.accountRevision &&
      (draftRevisions[target.key] ?? 0) == target.revision;

  void addChatDraftAttachments(
    ChatDraftTarget target,
    List<PendingAttachment> items,
  ) {
    if (items.isEmpty || !isCurrentDraft(target)) return;
    final combined = [...?draftAttachments[target.key], ...items];
    if (target.key == draftKey(target._cascadeId)) {
      _callSetDraftAttachments(target._cascadeId, combined);
    } else {
      writeDraftAttachments(target.key, combined);
    }
  }

  bool appendToChatDraft(String snippet, {ChatDraftTarget? target}) {
    final draft = target ?? _callCaptureChatDraft();
    if (snippet.isEmpty || !isCurrentDraft(draft)) return false;
    final current = draftTexts[draft.key] ?? '';
    final separator =
        current.isEmpty ||
            current.endsWith(' ') ||
            current.endsWith('\n') ||
            snippet.startsWith('\n')
        ? ''
        : '\n';
    writeDraftText(draft.key, '$current$separator$snippet');
    return true;
  }

  void notifyDraftChanged() {
    notifyListeners();
  }

  void removeProfile(String accountId) {
    draftTexts.removeWhere((key, _) => key.$1 == accountId);
    draftAttachments.removeWhere((key, _) => key.$1 == accountId);
    draftRevisions.removeWhere((key, _) => key.$1 == accountId);
  }
}
