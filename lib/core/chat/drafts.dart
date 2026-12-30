import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../models.dart';
import '../session.dart';
import 'state.dart';

String normalizeAttachmentPath(String path) {
  final normalized = p.normalize(p.absolute(path));
  return Platform.isWindows ? normalized.toLowerCase() : normalized;
}

List<PendingAttachment> mergeUniqueAttachments(
  List<PendingAttachment> existing,
  List<PendingAttachment> incoming,
) {
  final combined = List<PendingAttachment>.from(existing);
  final seenPaths = <String>{
    for (final item in existing)
      if (item.filePath != null && item.filePath!.isNotEmpty)
        normalizeAttachmentPath(item.filePath!),
  };
  final seenData = <String>{
    for (final item in existing)
      if (item.base64Data.isNotEmpty) item.base64Data,
  };
  for (final item in incoming) {
    final rawPath = item.filePath;
    final pathKey = (rawPath != null && rawPath.isNotEmpty)
        ? normalizeAttachmentPath(rawPath)
        : null;
    final dupPath = pathKey != null && seenPaths.contains(pathKey);
    final dupData =
        item.base64Data.isNotEmpty && seenData.contains(item.base64Data);
    if (dupPath || dupData) continue;
    if (pathKey != null) seenPaths.add(pathKey);
    if (item.base64Data.isNotEmpty) seenData.add(item.base64Data);
    combined.add(item);
  }
  return combined;
}

class ChatDraftTarget {
  const ChatDraftTarget._(
    this._cascadeId,
    this.key,
    this.revision,
    this.accountRevision,
    this.newDraftRevision,
  );

  final String? _cascadeId;
  String? get cascadeId => _cascadeId;
  final (String profileId, String name) key;
  final int revision;
  final int accountRevision;
  final int newDraftRevision;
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
  final Map<
    (String, String),
    ({String cascadeId, int accountRevision, int newDraftRevision})
  >
  createdConversations = {};
  int newDraftRevision = 0;

  (String, String) draftKey(String? cascadeId, {bool split = false}) {
    final profileId = _readActiveAccount().id;
    if (cascadeId == null) {
      return (profileId, 'new/${_state.draftProject?.id ?? ''}');
    }
    return (profileId, split ? 'split/$cascadeId' : 'chat/$cascadeId');
  }

  final _draftPresenceChanges = ChangeNotifier();

  Listenable get draftChanges => this;

  /// Fires only when a conversation transitions between having a draft and
  /// having no draft, so sidebar draft indicators update without waking root
  /// or sidebar-wide listeners on every keystroke.
  Listenable get draftPresenceChanges => _draftPresenceChanges;

  void _notifyDraftPresence() {
    if (!_session.disposed) _draftPresenceChanges.notifyListeners();
  }

  bool _hasDraftForKey((String, String) key) {
    final text = draftTexts[key];
    if (text != null && text.trim().isNotEmpty) return true;
    final attachments = draftAttachments[key];
    return attachments != null && attachments.isNotEmpty;
  }

  bool hasDraft(String? cascadeId, {bool split = false}) =>
      _hasDraftForKey(draftKey(cascadeId, split: split));

  bool _isSidebarDraftKey((String, String) key) =>
      key.$1 == _readActiveAccount().id && key.$2.startsWith('chat/');

  String getDraftText(String? cascadeId, {bool split = false}) =>
      draftTexts[draftKey(cascadeId, split: split)] ?? '';

  void setDraftText(String? cascadeId, String text, {bool split = false}) =>
      writeDraftText(draftKey(cascadeId, split: split), text);

  void writeDraftText((String, String) key, String text) {
    if (_session.disposed || (draftTexts[key] ?? '') == text) return;
    final hadDraft = _hasDraftForKey(key);
    if (text.isEmpty) {
      draftTexts.remove(key);
    } else {
      draftTexts[key] = text;
    }
    final hasDraftNow = _hasDraftForKey(key);
    notifyListeners();
    if (hadDraft != hasDraftNow && _isSidebarDraftKey(key)) {
      _notifyDraftPresence();
    }
    _notify({ChangeSlice.draft});
  }

  List<PendingAttachment> getDraftAttachments(
    String? cascadeId, {
    bool split = false,
  }) => List<PendingAttachment>.from(
    draftAttachments[draftKey(cascadeId, split: split)] ?? const [],
  );

  void setDraftAttachments(
    String? cascadeId,
    List<PendingAttachment> items, {
    bool split = false,
  }) => writeDraftAttachments(draftKey(cascadeId, split: split), items);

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
    final hadDraft = _hasDraftForKey(key);
    if (items.isEmpty) {
      draftAttachments.remove(key);
    } else {
      draftAttachments[key] = List.of(items);
    }
    final hasDraftNow = _hasDraftForKey(key);
    notifyListeners();
    if (hadDraft != hasDraftNow && _isSidebarDraftKey(key)) {
      _notifyDraftPresence();
    }
    _notify({ChangeSlice.draft});
  }

  void moveDraft((String, String) from, (String, String) to) {
    if (_session.disposed || from == to) return;
    final hadFrom = _hasDraftForKey(from);
    final hadTo = _hasDraftForKey(to);
    final fromText = draftTexts.remove(from);
    final fromAttachments = draftAttachments.remove(from);
    if (fromText == null && fromAttachments == null) return;
    draftRevisions[from] = (draftRevisions[from] ?? 0) + 1;
    if (fromText != null && fromText.isNotEmpty) {
      final toText = draftTexts[to] ?? '';
      draftTexts[to] = toText.isEmpty ? fromText : '$toText\n$fromText';
    }
    if (fromAttachments != null && fromAttachments.isNotEmpty) {
      draftAttachments[to] = mergeUniqueAttachments(
        draftAttachments[to] ?? const [],
        fromAttachments,
      );
    }
    final presenceChanged =
        (hadFrom != _hasDraftForKey(from) && _isSidebarDraftKey(from)) ||
        (hadTo != _hasDraftForKey(to) && _isSidebarDraftKey(to));
    notifyListeners();
    if (presenceChanged) _notifyDraftPresence();
    _notify({ChangeSlice.draft});
  }

  void recordCreatedConversation(ChatDraftTarget source, String cascadeId) {
    if (_session.disposed || cascadeId.isEmpty) return;
    createdConversations[source.key] = (
      cascadeId: cascadeId,
      accountRevision: source.accountRevision,
      newDraftRevision: source.newDraftRevision,
    );
  }

  String? createdConversationFor(ChatDraftTarget target) {
    final record = createdConversations[target.key];
    if (record == null ||
        record.accountRevision != target.accountRevision ||
        record.newDraftRevision != target.newDraftRevision) {
      return null;
    }
    return record.cascadeId;
  }

  bool isSameAccount(ChatDraftTarget target) =>
      !_session.disposed &&
      _state.conversationAccountRevision == target.accountRevision;

  void clearDraft(String? cascadeId, {bool split = false}) {
    if (_session.disposed) return;
    final key = draftKey(cascadeId, split: split);
    final hadDraft = _hasDraftForKey(key);
    draftRevisions[key] = (draftRevisions[key] ?? 0) + 1;
    final text = draftTexts.remove(key);
    final attachments = draftAttachments.remove(key);
    if (text != null || attachments != null) {
      notifyListeners();
      if (hadDraft && !split && _isSidebarDraftKey(key)) {
        _notifyDraftPresence();
      }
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
      newDraftRevision,
    );
  }

  ChatDraftTarget? captureSplitDraft(String? cascadeId) {
    if (cascadeId == null) return null;
    final key = draftKey(cascadeId, split: true);
    return ChatDraftTarget._(
      cascadeId,
      key,
      draftRevisions[key] ?? 0,
      _state.conversationAccountRevision,
      newDraftRevision,
    );
  }

  bool isCurrentDraft(ChatDraftTarget target) =>
      !_session.disposed &&
      _state.conversationAccountRevision == target.accountRevision &&
      (draftRevisions[target.key] ?? 0) == target.revision &&
      (target._cascadeId != null ||
          newDraftRevision == target.newDraftRevision);

  void addChatDraftAttachments(
    ChatDraftTarget target,
    List<PendingAttachment> items,
  ) {
    if (items.isEmpty || !isCurrentDraft(target)) return;
    final existing = draftAttachments[target.key] ?? const <PendingAttachment>[];
    final combined = mergeUniqueAttachments(existing, items);
    if (combined.length == existing.length) return;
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
    createdConversations.removeWhere((key, _) => key.$1 == accountId);
  }

  @override
  void dispose() {
    _draftPresenceChanges.dispose();
    super.dispose();
  }
}
