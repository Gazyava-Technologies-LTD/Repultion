import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import '../../../l10n/strings.dart';
import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/controllers/workspace.dart' show WorkspaceController;
import '../../../core/diag_reporter.dart';
import '../../../core/models.dart';
import '../../widgets/chat_composer_shortcuts.dart';
import '../../widgets/composer_popovers.dart';
import '../../widgets/composer_status_text.dart';
import '../../widgets/create_project_dialog.dart';
import '../../widgets/image_lightbox.dart';
import '../../widgets/model_picker_popover.dart';
import '../../widgets/permission_picker_popover.dart';
import '../../widgets/ssh_host_dialog.dart';
import '../../widgets/verification_required_card.dart';
import 'attachments.dart';
import 'candidates.dart';
import 'composer.dart';
import 'mcp.dart';
import 'queued_message.dart';
import 'suggestions.dart';
import 'voice_controls.dart';

class ChatComposer extends StatefulWidget {
  const ChatComposer({
    super.key,
    required this.controller,
    required this.isEmptyDraft,
    required this.onOpenPlugins,
    required this.onSend,
    this.onSendImmediately,
    this.onOpenSettings,
    this.onOpenBackgroundTask,
    this.hasInlineRunningTaskLink = false,
  });

  final AgyController controller;
  final bool isEmptyDraft;
  final VoidCallback onOpenPlugins;
  final VoidCallback? onOpenSettings;
  final ValueChanged<String?>? onOpenBackgroundTask;
  final bool hasInlineRunningTaskLink;
  final Future<void> Function(String, List<PendingAttachment>) onSend;

  /// Sends bypassing the queue while the agent is busy. Falls back to
  /// `sendMessage(forceImmediate: true)` when not provided.
  final Future<void> Function(String, List<PendingAttachment>)?
  onSendImmediately;

  @override
  ChatComposerState createState() => ChatComposerState();
}

class ChatComposerState extends State<ChatComposer> {
  late final ComposerTextEditingController _inputCtrl =
      ComposerTextEditingController(
        resolveCommandIcon: _resolveInlineCommandIcon,
        resolveConversationChip: (cid, fallback) =>
            widget.controller.conversationChipInfo(cid, fallbackTitle: fallback),
      );
  late final FocusNode _inputFocusNode;
  final _composerStatusScrollCtrl = ScrollController(keepScrollOffset: false);
  final _mentionScrollCtrl = ScrollController(keepScrollOffset: false);
  final _slashScrollCtrl = ScrollController(keepScrollOffset: false);
  final List<PendingAttachment> _attachments = [];
  String _slashQuery = '';
  int _slashStartOffset = -1;
  int _slashSelectedIndex = 0;
  bool _slashDismissed = false;
  bool _slashOpenedExplicitly = false;
  String _slashExplicitPrefix = '';
  bool _slashNavigated = false;
  String? _mentionQuery; // non-null when typing @...
  int _mentionStartOffset = -1;
  int _mentionSelectedIndex = 0;
  bool _mentionDismissed = false;
  Timer? _mentionSearchTimer;
  int _mentionSearchRequestId = 0;
  int? _mentionSearchServerContext;
  String? _mentionSearchWorkspaceUri;
  List<String> _mentionWorkspaceFiles = const [];
  final Map<(int, String, String), List<String>> _mentionSearchCache = {};
  AgyController? _lastMentionController;
  String? _lastMentionQuery;
  List<String> _lastMentionWorkspaceFiles = const [];
  int _lastMentionWorkspaceFilesLen = 0;
  List<MentionCandidate> _lastMentionMatches = const [];
  bool _hasInput = false;
  String? _lastCascadeId;
  late int _lastNewDraftRevision;
  bool _syncingDraft = false;
  SuggestedUserInput? _suggestedUserInput;
  String? _suggestedInputTurnKey;
  InputCompletionResult? _ghostCompletion;
  DateTime? _ghostCompletionShownAt;
  Timer? _completionTimer;
  int _completionRequestSeq = 0;
  bool _pasteInFlight = false;
  DateTime? _lastKeyPasteAt;
  DateTime? _lastNativePasteAt;
  bool _isDraggingFiles = false;
  VoidCallback? _unregisterVoiceHandler;
  VoidCallback? _unregisterNativePaste;
  static final List<ChatComposerState> _dropHandlerOwners = [];
  static const MethodChannel _dropChannel = MethodChannel('agy_client/drop');
  static const MethodChannel _linuxFilePickerChannel = MethodChannel(
    'agy_client/file_picker',
  );

  @override
  void initState() {
    super.initState();
    final ctrl = widget.controller;
    _lastCascadeId = ctrl.activeCascadeId;
    _lastNewDraftRevision = ctrl.newDraftRevision;
    final savedText = ctrl.getDraftText(_lastCascadeId);
    _inputCtrl.setSerializedText(savedText);
    _hasInput = savedText.trim().isNotEmpty;
    _attachments.addAll(ctrl.getDraftAttachments(_lastCascadeId));
    _inputCtrl.addListener(_onInputChanged);

    _inputFocusNode = FocusNode(onKeyEvent: _handleInputKeyEvent);
    ctrl.mainConversationChanges.addListener(_syncDraft);
    ctrl.draftChanges.addListener(_syncDraft);
    _unregisterVoiceHandler = ctrl.registerVoiceTranscriptHandler(
      'main',
      _insertVoiceTranscript,
    );
    _unregisterNativePaste = NativePasteBridge.register(_handleNativePaste);
    _dropHandlerOwners
      ..remove(this)
      ..add(this);
    _dropChannel.setMethodCallHandler(_handleNativeDrop);
  }

  @override
  void didUpdateWidget(covariant ChatComposer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller == widget.controller) return;
    _unregisterVoiceHandler?.call();
    oldWidget.controller.mainConversationChanges.removeListener(_syncDraft);
    oldWidget.controller.draftChanges.removeListener(_syncDraft);
    widget.controller.mainConversationChanges.addListener(_syncDraft);
    widget.controller.draftChanges.addListener(_syncDraft);
    _unregisterVoiceHandler = widget.controller.registerVoiceTranscriptHandler(
      'main',
      _insertVoiceTranscript,
    );
    _syncDraft(notify: false);
  }

  bool _insertVoiceTranscript(String transcript) {
    if (!mounted) return false;
    insertTranscriptAtSelection(_inputCtrl, transcript);
    focusComposerIfAppropriate(_inputFocusNode);
    return true;
  }

  void _syncDraft({bool notify = true}) {
    final ctrl = widget.controller;
    final id = ctrl.activeCascadeId;
    final revision = ctrl.newDraftRevision;
    final changedConversation =
        id != _lastCascadeId ||
        (id == null && revision != _lastNewDraftRevision);
    _lastCascadeId = id;
    _lastNewDraftRevision = revision;
    if (changedConversation) {
      _slashOpenedExplicitly = false;
      _slashExplicitPrefix = '';
      _slashNavigated = false;
      _slashQuery = '';
      _slashStartOffset = -1;
      _slashSelectedIndex = 0;
      _slashDismissed = false;
      _mentionQuery = null;
      _mentionStartOffset = -1;
      _mentionSelectedIndex = 0;
      _mentionDismissed = false;
      _mentionWorkspaceFiles = const [];
      _mentionSearchTimer?.cancel();
      _mentionSearchRequestId++;
      _clearGhostCompletion(feedback: 3);
      _suggestedUserInput = null;
      _suggestedInputTurnKey = null;
    }
    final text = ctrl.getDraftText(id);
    if (text != _inputCtrl.serializedText) {
      final selection = _inputCtrl.selection;
      final keepSelection =
          !changedConversation &&
          text.startsWith(_inputCtrl.serializedText) &&
          selection.isValid;
      _syncingDraft = true;
      try {
        _inputCtrl.setSerializedText(
          text,
          selection: keepSelection ? selection : null,
        );
      } finally {
        _syncingDraft = false;
      }
    }
    final attachments = ctrl.getDraftAttachments(id);
    final attachmentsChanged = !listEquals(_attachments, attachments);
    if (attachmentsChanged) {
      if (notify && mounted) {
        setState(() {
          _attachments
            ..clear()
            ..addAll(attachments);
        });
      } else {
        _attachments
          ..clear()
          ..addAll(attachments);
      }
    } else if (changedConversation && notify && mounted) {
      setState(() {});
    }
  }

  Future<void> _handleNativeDrop(MethodCall call) async {
    if (call.method == 'onDragStateChanged') {
      final raw = call.arguments;
      final dragging = switch (raw) {
        final bool b => b,
        final Map m => m['active'] == true,
        _ => false,
      };
      if (mounted && _isDraggingFiles != dragging) {
        setState(() => _isDraggingFiles = dragging);
      }
      return;
    }
    if (call.method != 'onFilesDropped') return;
    if (mounted && _isDraggingFiles) {
      setState(() => _isDraggingFiles = false);
    }
    final raw = call.arguments;
    if (raw is! List) return;
    final paths = raw
        .map((item) => item?.toString() ?? '')
        .where((s) => s.trim().isNotEmpty)
        .toList();
    if (paths.isEmpty) return;
    await _attachDroppedOrPastedPaths(paths);
  }

  Future<void> _attachDroppedOrPastedPaths(
    List<String> rawPaths, {
    ChatDraftTarget? target,
    AgyController? controller,
  }) async {
    final ctrl = controller ?? widget.controller;
    final draft = target ?? ctrl.captureChatDraft();
    final cascadeId = ctrl.activeCascadeId;
    final filePaths = <String>[];
    final folderMentions = StringBuffer();
    var skippedUnreadable = 0;
    for (final rawPath in rawPaths) {
      final trimmed = rawPath.trim();
      if (trimmed.isEmpty) continue;
      final path = fileUriToPath(trimmed);
      if (path.isEmpty) {
        skippedUnreadable++;
        continue;
      }
      final type = await FileSystemEntity.type(path);
      if (!mounted || !identical(widget.controller, ctrl)) return;
      if (type == FileSystemEntityType.directory) {
        folderMentions.write('${formatMentionPath(path)} ');
      } else if (type == FileSystemEntityType.file) {
        filePaths.add(path);
      } else {
        skippedUnreadable++;
      }
    }
    if (folderMentions.isNotEmpty &&
        ctrl.appendToChatDraft(folderMentions.toString(), target: draft) &&
        ctrl.activeCascadeId == cascadeId) {
      _inputFocusNode.requestFocus();
    }
    var skippedTooLarge = 0;
    var skippedTotalLimit = 0;
    var skippedDuplicate = 0;
    if (filePaths.isNotEmpty) {
      final result = await _attachFilePaths(
        filePaths,
        target: draft,
        controller: ctrl,
        reportSkipped: false,
      );
      skippedTooLarge += result.skippedTooLarge;
      skippedTotalLimit += result.skippedTotalLimit;
      skippedDuplicate += result.skippedDuplicate;
      skippedUnreadable += result.skippedUnreadable;
    }
    if (mounted && identical(widget.controller, ctrl)) {
      _reportSkippedAttachments(
        ctrl,
        skippedTooLarge: skippedTooLarge,
        skippedTotalLimit: skippedTotalLimit,
        skippedDuplicate: skippedDuplicate,
        skippedUnreadable: skippedUnreadable,
      );
    }
  }

  static bool _isNonLatinKey(LogicalKeyboardKey key) {
    final id = key.keyId;
    // Plane-0/supplementary non-Latin scripts (Greek, Cyrillic, Hebrew, Arabic,
    // Indic, Thai, CJK, Hangul, etc.) start at U+0370; Latin/Dvorak/Colemak/Bepo
    // stay below it so their remapped Ctrl shortcuts are never hijacked.
    return id >= 0x00000370 && id <= 0x0010FFFF;
  }

  void _reportSkippedAttachments(
    AgyController ctrl, {
    required int skippedTooLarge,
    int skippedTotalLimit = 0,
    int skippedDuplicate = 0,
    required int skippedUnreadable,
  }) {
    if (skippedTooLarge == 0 &&
        skippedTotalLimit == 0 &&
        skippedDuplicate == 0 &&
        skippedUnreadable == 0) {
      return;
    }
    if (skippedTooLarge > 0 &&
        skippedTotalLimit == 0 &&
        skippedDuplicate == 0 &&
        skippedUnreadable == 0) {
      ctrl.setInAppNotice(
        skippedTooLarge == 1
            ? context.tr('Attachment exceeds 15 MB limit')
            : context.tr('{0} attachments exceed 15 MB limit', [skippedTooLarge]),
      );
      return;
    }
    if (skippedTotalLimit > 0 &&
        skippedTooLarge == 0 &&
        skippedDuplicate == 0 &&
        skippedUnreadable == 0) {
      ctrl.setInAppNotice(context.tr('Total attachments exceed 20 MB limit'));
      return;
    }
    if (skippedDuplicate > 0 &&
        skippedTooLarge == 0 &&
        skippedTotalLimit == 0 &&
        skippedUnreadable == 0) {
      ctrl.setInAppNotice(
        skippedDuplicate == 1
            ? context.tr('Skipped duplicate attachment')
            : context.tr('Skipped {0} duplicate attachments', [skippedDuplicate]),
      );
      return;
    }
    if (skippedUnreadable > 0 &&
        skippedTooLarge == 0 &&
        skippedTotalLimit == 0 &&
        skippedDuplicate == 0) {
      ctrl.setInAppNotice(
        skippedUnreadable == 1
            ? context.tr('Could not read selected file')
            : context.tr('Could not read {0} selected files', [skippedUnreadable]),
      );
      return;
    }
    final reasons = <String>[
      if (skippedTooLarge > 0) context.tr('{0} oversized', [skippedTooLarge]),
      if (skippedTotalLimit > 0) context.tr('{0} over 20 MB total limit', [skippedTotalLimit]),
      if (skippedDuplicate > 0) context.tr('{0} duplicate', [skippedDuplicate]),
      if (skippedUnreadable > 0) context.tr('{0} unreadable', [skippedUnreadable]),
    ];
    ctrl.setInAppNotice(context.tr('Skipped {0} attachments', [reasons.join(', ')]));
  }

  Future<void> _handlePasteShortcut() async {
    if (_pasteInFlight) return;
    _pasteInFlight = true;
    try {
      final ctrl = widget.controller;
      final target = ctrl.captureChatDraft();
      final cascadeId = target.cascadeId;
      final serverContext = ctrl.serverContext;
      final wasRunning = ctrl.serverStatus.isRunning;
      bool isSameContext() {
        if (!mounted ||
            !identical(widget.controller, ctrl) ||
            !_inputFocusNode.hasFocus ||
            (wasRunning && !ctrl.serverStatus.isRunning)) {
          return false;
        }
        final live = ctrl.captureChatDraft();
        return ctrl.serverContext == serverContext &&
            live.cascadeId == cascadeId &&
            live.key == target.key &&
            live.accountRevision == target.accountRevision &&
            live.newDraftRevision == target.newDraftRevision;
      }

      final Map<String, dynamic> clip;
      try {
        clip = await ctrl.readClipboardMedia();
      } catch (e, st) {
        reportCaughtError('CLIPBOARD_PASTE', e, st);
        return;
      }
      if (!mounted || !isSameContext()) return;

      final kind = clip['kind']?.toString() ?? 'none';
      if (kind == 'image') {
        final b64 = clip['base64Data']?.toString() ?? '';
        final mime = clip['mimeType']?.toString() ?? 'image/png';
        if (b64.isNotEmpty) {
          final byteLen = estimateBase64DecodedBytes(b64);
          final existingBytes = _attachments.fold<int>(
            0,
            (sum, att) => sum + estimateBase64DecodedBytes(att.base64Data),
          );
          if (byteLen > kMaxAttachmentBytes) {
            final sizeMb = (byteLen / (1024 * 1024)).toStringAsFixed(1);
            ctrl.setInAppNotice(context.tr('Attachment exceeds 15 MB limit'));
            ctrl.setLastError(
              context.tr('Pasted image is {0} MB, which exceeds the 15 MB attachment limit.', [sizeMb]),
            );
            return;
          }
          if (_attachments.any((att) => att.base64Data == b64)) {
            ctrl.setInAppNotice(context.tr('Skipped duplicate attachment'));
            return;
          }
          if (existingBytes + byteLen > kMaxTotalAttachmentBytes) {
            final totalMb = ((existingBytes + byteLen) / (1024 * 1024))
                .toStringAsFixed(1);
            ctrl.setInAppNotice(context.tr('Total attachments exceed 20 MB limit'));
            ctrl.setLastError(
              context.tr('Total attachments ({0} MB) exceed the 20 MB limit.', [totalMb]),
            );
            return;
          }
          final ts = DateTime.now().millisecondsSinceEpoch;
          final ext = extensionForImageMime(mime);
          setState(() {
            _attachments.add(
              PendingAttachment(
                name: 'pasted_image_$ts$ext',
                mimeType: mime,
                base64Data: b64,
              ),
            );
          });
          ctrl.setDraftAttachments(cascadeId, _attachments);
          return;
        }
      } else if (kind == 'files') {
        final rawPaths = clip['paths'] as List<dynamic>? ?? const [];
        final paths = rawPaths
            .map((e) => e.toString())
            .where((s) => s.trim().isNotEmpty)
            .toList();
        if (paths.isNotEmpty) {
          await _attachDroppedOrPastedPaths(
            paths,
            target: target,
            controller: ctrl,
          );
          return;
        }
      }
      await _pastePlainText(wasRunning: wasRunning);
    } finally {
      _pasteInFlight = false;
    }
  }

  Future<void> _pastePlainText({required bool wasRunning}) async {
    if (!mounted ||
        !_inputFocusNode.hasFocus ||
        (wasRunning && !widget.controller.serverStatus.isRunning)) {
      return;
    }
    EditableTextState? editableState;
    void findEditable(Element element) {
      if (editableState != null) return;
      if (element is StatefulElement && element.state is EditableTextState) {
        final candidate = element.state as EditableTextState;
        if (identical(candidate.widget.focusNode, _inputFocusNode)) {
          editableState = candidate;
          return;
        }
      }
      element.visitChildElements(findEditable);
    }

    (context as Element).visitChildElements(findEditable);
    if (editableState != null) {
      await editableState!.pasteText(SelectionChangedCause.keyboard);
    }
  }

  bool _handleNativePaste() {
    if (!mounted || !_inputFocusNode.hasFocus) return false;
    _triggerPaste(fromNativeBridge: true);
    return true;
  }

  void _triggerPaste({bool fromNativeBridge = false}) {
    final now = DateTime.now();
    const dedupeWindow = Duration(milliseconds: 120);
    if (fromNativeBridge) {
      if (_pasteInFlight) return;
      final lastKey = _lastKeyPasteAt;
      if (lastKey != null && now.difference(lastKey) < dedupeWindow) return;
      _lastNativePasteAt = now;
    } else {
      final lastNative = _lastNativePasteAt;
      if (lastNative != null && now.difference(lastNative) < dedupeWindow) {
        return;
      }
      _lastKeyPasteAt = now;
    }
    unawaited(_handlePasteShortcut());
  }

  KeyEventResult _handleInputKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }

    final isKeyDown = event is KeyDownEvent;
    final isEnterKey =
        event.logicalKey == LogicalKeyboardKey.enter ||
        event.logicalKey == LogicalKeyboardKey.numpadEnter;
    final keyboard = HardwareKeyboard.instance;
    final isCtrlOrMeta = keyboard.isControlPressed || keyboard.isMetaPressed;
    final isPlainEnter =
        isKeyDown && isEnterKey && !isCtrlOrMeta && !keyboard.isShiftPressed;

    // Native Ctrl+V / Cmd+V (supports non-Latin layouts via physicalKey) and
    // Shift+Insert paste for screenshots & copied files.
    final isCtrlV =
        isKeyDown &&
        isCtrlOrMeta &&
        !keyboard.isAltPressed &&
        (event.logicalKey == LogicalKeyboardKey.keyV ||
            (event.physicalKey == PhysicalKeyboardKey.keyV &&
                _isNonLatinKey(event.logicalKey)));
    final isShiftInsert =
        isKeyDown &&
        !isCtrlOrMeta &&
        !keyboard.isAltPressed &&
        keyboard.isShiftPressed &&
        event.logicalKey == LogicalKeyboardKey.insert;
    if (isCtrlV || isShiftInsert) {
      _triggerPaste();
      return KeyEventResult.handled;
    }

    if (isImeComposing(_inputCtrl.value)) {
      return KeyEventResult.ignored;
    }

    // Keyboard navigation when the @ mention popover is open.
    final mentionMatches = _resolveMentionMatches(widget.controller);
    if (mentionMatches.isNotEmpty) {
      if (event.logicalKey == LogicalKeyboardKey.arrowDown ||
          event.logicalKey == LogicalKeyboardKey.arrowUp) {
        final direction = event.logicalKey == LogicalKeyboardKey.arrowDown
            ? 1
            : -1;
        setState(() {
          _mentionSelectedIndex =
              (_mentionSelectedIndex + direction) % mentionMatches.length;
        });
        _revealSuggestion(_mentionScrollCtrl, _mentionSelectedIndex);
        return KeyEventResult.handled;
      }
      if (isKeyDown && event.logicalKey == LogicalKeyboardKey.escape) {
        _mentionSearchTimer?.cancel();
        setState(() => _mentionDismissed = true);
        return KeyEventResult.handled;
      }
      if (isKeyDown &&
          (event.logicalKey == LogicalKeyboardKey.tab || isPlainEnter)) {
        final chosen =
            mentionMatches[_mentionSelectedIndex.clamp(
              0,
              mentionMatches.length - 1,
            )];
        _applyMention(chosen);
        return KeyEventResult.handled;
      }
    }

    // Keyboard navigation when the slash command pool popover is open.
    final slashMatches = matchingSlashCommands(
      widget.controller,
      _slashDismissed ? '' : _slashQuery,
    );
    if (slashMatches.isNotEmpty) {
      if (event.logicalKey == LogicalKeyboardKey.arrowDown ||
          event.logicalKey == LogicalKeyboardKey.arrowUp) {
        final direction = event.logicalKey == LogicalKeyboardKey.arrowDown
            ? 1
            : -1;
        setState(() {
          _slashSelectedIndex =
              (_slashSelectedIndex + direction) % slashMatches.length;
          _slashNavigated = true;
        });
        _revealSuggestion(_slashScrollCtrl, _slashSelectedIndex);
        return KeyEventResult.handled;
      }
      if (isKeyDown && event.logicalKey == LogicalKeyboardKey.escape) {
        setState(() {
          _slashDismissed = true;
          _slashOpenedExplicitly = false;
          _slashExplicitPrefix = '';
          _slashNavigated = false;
        });
        return KeyEventResult.handled;
      }
      if (isKeyDown && event.logicalKey == LogicalKeyboardKey.tab) {
        final chosen =
            slashMatches[_slashSelectedIndex.clamp(0, slashMatches.length - 1)];
        _applySlashCommand(chosen);
        return KeyEventResult.handled;
      }
      if (isPlainEnter && (_slashQuery.length > 1 || _slashNavigated)) {
        final chosen =
            slashMatches[_slashSelectedIndex.clamp(0, slashMatches.length - 1)];
        final text = _inputCtrl.text;
        final cursor = _inputCtrl.selection.baseOffset.clamp(0, text.length);
        final start = _slashStartOffset >= 0 && _slashStartOffset <= cursor
            ? _slashStartOffset
            : 0;
        final activeToken = text.substring(start, cursor).trim().toLowerCase();
        if (activeToken != chosen.name.toLowerCase() ||
            !isChatSendKey(
              event,
              widget.controller.settings.sendKeyMode,
              value: _inputCtrl.value,
            )) {
          _applySlashCommand(chosen);
          return KeyEventResult.handled;
        }
      }
    }

    if (isKeyDown &&
        event.logicalKey == LogicalKeyboardKey.tab &&
        _ghostCompletion != null) {
      _acceptGhostCompletion();
      return KeyEventResult.handled;
    }

    if (isKeyDown &&
        event.logicalKey == LogicalKeyboardKey.escape &&
        _ghostCompletion != null) {
      _clearGhostCompletion(feedback: 2);
      setState(() {});
      return KeyEventResult.handled;
    }

    if (isKeyDown && event.logicalKey == LogicalKeyboardKey.escape) {
      if (widget.controller.isVoiceModeActive) {
        widget.controller.stopVoiceMode();
        return KeyEventResult.handled;
      }
      final voice = widget.controller.voiceState;
      if ((voice.isRecording || voice.isTranscribing) &&
          (voice.targetKey == null || voice.targetKey == 'main')) {
        widget.controller.cancelVoiceInput();
        return KeyEventResult.handled;
      }
    }

    if (isChatSendKey(
      event,
      widget.controller.settings.sendKeyMode,
      value: _inputCtrl.value,
    )) {
      _submit();
      return KeyEventResult.handled;
    }
    if (isChatSendKeyRepeat(
      event,
      widget.controller.settings.sendKeyMode,
      value: _inputCtrl.value,
    )) {
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _revealSuggestion(ScrollController controller, int index) {
    _scrollToComposerSuggestions();
    if (!controller.hasClients || !controller.position.hasContentDimensions) {
      return;
    }
    final position = controller.position;
    final rowHeight = suggestionRowHeight(context);
    final top = suggestionListPadding + index * rowHeight;
    final bottom = top + rowHeight;
    final target =
        top < position.pixels || rowHeight >= position.viewportDimension
        ? top
        : math.max(position.pixels, bottom - position.viewportDimension);
    final offset = target.clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    );
    if (offset != position.pixels) controller.jumpTo(offset.toDouble());
  }

  void _scrollToComposerSuggestions() {
    if (_composerStatusScrollCtrl.hasClients &&
        _composerStatusScrollCtrl.offset != 0) {
      _composerStatusScrollCtrl.jumpTo(0);
    }
  }

  Future<AttachmentReadResult> _attachFilePaths(
    List<String> paths, {
    ChatDraftTarget? target,
    AgyController? controller,
    bool reportSkipped = true,
  }) async {
    final ctrl = controller ?? widget.controller;
    final draft = target ?? ctrl.captureChatDraft();
    final result = await readPendingAttachmentsDetailed(
      paths,
      existing: ctrl.getDraftAttachments(draft.cascadeId),
    );
    if (result.added.isNotEmpty) {
      ctrl.addChatDraftAttachments(draft, result.added);
    }
    if (reportSkipped && mounted && identical(widget.controller, ctrl)) {
      _reportSkippedAttachments(
        ctrl,
        skippedTooLarge: result.skippedTooLarge,
        skippedTotalLimit: result.skippedTotalLimit,
        skippedDuplicate: result.skippedDuplicate,
        skippedUnreadable: result.skippedUnreadable,
      );
    }
    return result;
  }

  void _applySlashCommand(SlashCommandItem cmd) {
    final text = _inputCtrl.text;
    final cursor = _inputCtrl.selection.baseOffset.clamp(0, text.length);
    final start = _slashStartOffset >= 0 && _slashStartOffset <= cursor
        ? _slashStartOffset
        : 0;
    final replacement = '${cmd.name} ';
    final next = text.replaceRange(start, cursor, replacement);
    _inputCtrl.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: start + replacement.length),
    );
    setState(() {
      _slashQuery = '';
      _slashStartOffset = -1;
      _slashSelectedIndex = 0;
      _slashDismissed = false;
      _slashOpenedExplicitly = false;
      _slashExplicitPrefix = '';
      _slashNavigated = false;
    });
    _inputFocusNode.requestFocus();
  }

  void _applyMention(MentionCandidate item) {
    final text = _inputCtrl.text;
    final cursor = _inputCtrl.selection.baseOffset.clamp(0, text.length);
    final start = _mentionStartOffset >= 0 && _mentionStartOffset <= cursor
        ? _mentionStartOffset
        : cursor;
    final keepOpen = item.insertText.endsWith(':');
    final isFence = item.insertText.startsWith('```');
    final needsLeadingNewline =
        isFence && start > 0 && text.codeUnitAt(start - 1) != 0x0A;
    final after = text.substring(cursor);
    final replacement = keepOpen
        ? item.insertText
        : isFence
        ? '${needsLeadingNewline ? '\n' : ''}${item.insertText}${after.startsWith('\n') ? '' : '\n'}'
        : '${item.insertText} ';
    final next = text.replaceRange(start, cursor, replacement);
    final nextQuery = keepOpen
        ? item.insertText.replaceFirst('@', '').toLowerCase()
        : null;
    _mentionSearchTimer?.cancel();
    _mentionSearchRequestId++;
    setState(() {
      _mentionQuery = nextQuery;
      _mentionStartOffset = keepOpen ? start : -1;
      _mentionSelectedIndex = 0;
      _mentionDismissed = false;
      _mentionWorkspaceFiles = const [];
    });
    _inputCtrl.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: start + replacement.length),
    );
    _inputFocusNode.requestFocus();
  }

  void _scheduleWorkspaceMentionSearch(String? query) {
    _mentionSearchTimer?.cancel();
    final ctrl = widget.controller;
    final serverContext = ctrl.serverContext;
    final wsUri = ctrl.settings.activeWorkspaceUri;
    if (wsUri != _mentionSearchWorkspaceUri ||
        serverContext != _mentionSearchServerContext) {
      _mentionSearchCache.clear();
      _mentionSearchServerContext = serverContext;
      _mentionSearchWorkspaceUri = wsUri;
      _mentionWorkspaceFiles = const [];
    }
    final requestId = ++_mentionSearchRequestId;
    if (query == null ||
        query.isEmpty ||
        query.startsWith('symbol:') ||
        wsUri == null ||
        !ctrl.serverStatus.isRunning) {
      if (_mentionWorkspaceFiles.isNotEmpty) {
        setState(() => _mentionWorkspaceFiles = const []);
      }
      return;
    }
    final cacheKey = (serverContext, wsUri, query);
    final cached = _mentionSearchCache[cacheKey];
    if (cached != null) {
      if (!listEquals(_mentionWorkspaceFiles, cached)) {
        setState(() => _mentionWorkspaceFiles = cached);
      }
      return;
    }
    _mentionSearchTimer = Timer(const Duration(milliseconds: 120), () {
      if (!mounted ||
          !identical(widget.controller, ctrl) ||
          requestId != _mentionSearchRequestId ||
          _mentionDismissed ||
          ctrl.serverContext != serverContext ||
          ctrl.settings.activeWorkspaceUri != wsUri ||
          !ctrl.serverStatus.isRunning) {
        return;
      }
      unawaited(
        ctrl
            .queryWorkspaceFiles(query)
            .then((results) {
              if (!mounted ||
                  !identical(widget.controller, ctrl) ||
                  requestId != _mentionSearchRequestId ||
                  ctrl.serverContext != serverContext ||
                  ctrl.settings.activeWorkspaceUri != wsUri) {
                return;
              }
              if (results.isNotEmpty) {
                if (_mentionSearchCache.length >= 32) {
                  _mentionSearchCache.remove(_mentionSearchCache.keys.first);
                }
                _mentionSearchCache[cacheKey] = results;
              }
              if (!listEquals(_mentionWorkspaceFiles, results)) {
                setState(() => _mentionWorkspaceFiles = results);
              }
            })
            .catchError((Object e, StackTrace st) {
              reportCaughtError('FILE_SEARCH', e, st, 'DEBUG');
            }),
      );
    });
  }

  void _onInputChanged() {
    final text = _inputCtrl.text;
    final serialized = _inputCtrl.serializedText;
    if (!_syncingDraft) {
      widget.controller.setDraftText(_lastCascadeId, serialized);
    }
    final nextHasInput = serialized.trim().isNotEmpty;
    final rawCursor = _inputCtrl.selection.baseOffset;
    final cursor = rawCursor >= 0
        ? rawCursor.clamp(0, text.length)
        : text.length;

    // Detect active /command token only at the start of the message or after
    // explicit action insertion so trailing "/" in prose does not hijack Enter.
    var next = '';
    var nextSlashStart = -1;
    if (cursor >= 1 && cursor <= text.length) {
      final before = text.substring(0, cursor);
      final pattern = _slashOpenedExplicitly
          ? RegExp(r'(?:^|\s)/([^\s/]*)$')
          : RegExp(r'^\s*/([^\s/]*)$');
      final sm = pattern.firstMatch(before);
      if (sm != null) {
        final candidateStart = before.lastIndexOf('/');
        final keepExplicit =
            _slashOpenedExplicitly &&
            before.substring(0, candidateStart) == _slashExplicitPrefix;
        if (_slashOpenedExplicitly && !keepExplicit) {
          _slashOpenedExplicitly = false;
          _slashExplicitPrefix = '';
        }
        if (keepExplicit || RegExp(r'^\s*/([^\s/]*)$').hasMatch(before)) {
          next = '/${(sm.group(1) ?? '').toLowerCase()}';
          nextSlashStart = candidateStart;
        }
      } else {
        _slashOpenedExplicitly = false;
        _slashExplicitPrefix = '';
      }
    } else {
      _slashOpenedExplicitly = false;
      _slashExplicitPrefix = '';
    }

    // Detect active @mention token at cursor (preceded by start-of-string or whitespace).
    String? nextMention;
    int nextMentionStart = -1;
    if (cursor >= 1 && cursor <= text.length) {
      final before = text.substring(0, cursor);
      final m = RegExp(r'(?:^|\s)@([^\s@]*)$').firstMatch(before);
      if (m != null) {
        nextMention = (m.group(1) ?? '').toLowerCase();
        nextMentionStart = before.lastIndexOf('@');
      }
    }

    final mentionChanged =
        nextMention != _mentionQuery ||
        nextMentionStart != _mentionStartOffset;
    if (next != _slashQuery ||
        nextSlashStart != _slashStartOffset ||
        mentionChanged ||
        nextHasInput != _hasInput) {
      if (next != _slashQuery ||
          nextSlashStart != _slashStartOffset ||
          mentionChanged) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _scrollToComposerSuggestions();
        });
      }
      setState(() {
        if (next != _slashQuery || nextSlashStart != _slashStartOffset) {
          _slashQuery = next;
          _slashStartOffset = nextSlashStart;
          _slashSelectedIndex = 0;
          _slashDismissed = false;
          _slashNavigated = false;
        }
        if (mentionChanged) {
          _mentionQuery = nextMention;
          _mentionStartOffset = nextMentionStart;
          _mentionSelectedIndex = 0;
          _mentionDismissed = false;
        }
        _hasInput = nextHasInput;
      });
      if (mentionChanged) {
        _scheduleWorkspaceMentionSearch(nextMention);
      }
    }
    _scheduleGhostCompletion(
      text: text,
      cursor: cursor,
      blocked: next.isNotEmpty || nextMention != null,
    );
  }

  void _clearGhostCompletion({int? feedback}) {
    _completionTimer?.cancel();
    _completionTimer = null;
    _completionRequestSeq++;
    final active = _ghostCompletion;
    final shownAt = _ghostCompletionShownAt;
    _ghostCompletion = null;
    _ghostCompletionShownAt = null;
    if (active != null && feedback != null) {
      final duration = shownAt != null
          ? DateTime.now().difference(shownAt).inMilliseconds
          : 0;
      unawaited(
        widget.controller.sendInputCompletionFeedback(
          completionId: active.completionId,
          feedback: feedback,
          durationMs: duration,
          outputTextId: active.outputTextId,
        ),
      );
    }
  }

  void _scheduleGhostCompletion({
    required String text,
    required int cursor,
    required bool blocked,
  }) {
    if (_ghostCompletion != null) {
      _clearGhostCompletion(feedback: 3);
      if (mounted) setState(() {});
    } else {
      _completionTimer?.cancel();
      _completionRequestSeq++;
    }
    if (blocked ||
        _syncingDraft ||
        text.trim().length < 8 ||
        cursor < text.length ||
        !widget.controller.serverStatus.isRunning) {
      return;
    }
    final seq = ++_completionRequestSeq;
    final ctrl = widget.controller;
    final cascadeId = ctrl.activeCascadeId;
    _completionTimer = Timer(const Duration(milliseconds: 450), () {
      if (!mounted ||
          seq != _completionRequestSeq ||
          !identical(widget.controller, ctrl) ||
          _inputCtrl.text != text) {
        return;
      }
      unawaited(
        ctrl
            .getInputCompletion(
              content: text,
              cursor: cursor,
              cascadeId: cascadeId,
            )
            .then((result) {
              if (!mounted ||
                  seq != _completionRequestSeq ||
                  _inputCtrl.text != text ||
                  result == null ||
                  result.isEmpty) {
                return;
              }
              setState(() {
                _ghostCompletion = result;
                _ghostCompletionShownAt = DateTime.now();
              });
            })
            .catchError((Object e, StackTrace st) {
              reportCaughtError('INPUT_COMPLETION', e, st, 'DEBUG');
            }),
      );
    });
  }

  void _acceptGhostCompletion() {
    final comp = _ghostCompletion;
    if (comp == null) return;
    final text = _inputCtrl.text;
    final start = comp.startOffset.clamp(0, text.length);
    final end = comp.endOffset.clamp(start, text.length);
    final next = text.replaceRange(start, end, comp.replacement);
    final nextCursor = start + comp.replacement.length;
    _clearGhostCompletion(feedback: 1);
    _inputCtrl.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: nextCursor),
    );
    if (mounted) setState(() {});
    _inputFocusNode.requestFocus();
  }

  void _maybeFetchSuggestedUserInput(AgyController ctrl) {
    final cid = ctrl.activeCascadeId;
    final stepCount = ctrl.activeSteps.length;
    if (cid == null ||
        cid.isEmpty ||
        ctrl.activeIsRunning ||
        stepCount < 2 ||
        !ctrl.serverStatus.isRunning) {
      return;
    }
    final key = '$cid:$stepCount';
    if (_suggestedInputTurnKey == key) return;
    _suggestedInputTurnKey = key;
    unawaited(
      ctrl
          .getSuggestedUserInput(cascadeId: cid)
          .then((suggestion) {
            if (!mounted || _suggestedInputTurnKey != key) return;
            if (suggestion?.text != _suggestedUserInput?.text) {
              setState(() => _suggestedUserInput = suggestion);
            }
          })
          .catchError((Object e, StackTrace st) {
            reportCaughtError('SUGGESTED_USER_INPUT', e, st, 'DEBUG');
          }),
    );
  }

  List<MentionCandidate> _resolveMentionMatches(AgyController ctrl) {
    final query = _mentionDismissed ? null : _mentionQuery;
    if (query == null) return const [];
    if (identical(_lastMentionController, ctrl) &&
        _lastMentionQuery == query &&
        identical(_lastMentionWorkspaceFiles, _mentionWorkspaceFiles) &&
        _lastMentionWorkspaceFilesLen == _mentionWorkspaceFiles.length &&
        isMentionCandidatesCacheValid(
          ctrl,
          query,
          workspaceFiles: _mentionWorkspaceFiles,
        )) {
      return _lastMentionMatches;
    }
    final matches = matchingMentions(
      ctrl,
      query,
      workspaceFiles: _mentionWorkspaceFiles,
    );
    _lastMentionController = ctrl;
    _lastMentionQuery = query;
    _lastMentionWorkspaceFiles = _mentionWorkspaceFiles;
    _lastMentionWorkspaceFilesLen = _mentionWorkspaceFiles.length;
    _lastMentionMatches = matches;
    return matches;
  }

  @override
  void dispose() {
    _completionTimer?.cancel();
    _mentionSearchTimer?.cancel();
    _lastMentionController = null;
    _lastMentionWorkspaceFiles = const [];
    _lastMentionWorkspaceFilesLen = 0;
    _lastMentionMatches = const [];
    _unregisterNativePaste?.call();
    _unregisterNativePaste = null;
    _unregisterVoiceHandler?.call();
    _unregisterVoiceHandler = null;
    final wasTop =
        _dropHandlerOwners.isNotEmpty &&
        identical(_dropHandlerOwners.last, this);
    _dropHandlerOwners.remove(this);
    if (wasTop) {
      if (_dropHandlerOwners.isNotEmpty) {
        _dropChannel.setMethodCallHandler(
          _dropHandlerOwners.last._handleNativeDrop,
        );
      } else {
        _dropChannel.setMethodCallHandler(null);
      }
    }
    widget.controller.mainConversationChanges.removeListener(_syncDraft);
    widget.controller.draftChanges.removeListener(_syncDraft);
    _inputCtrl.removeListener(_onInputChanged);
    _inputCtrl.dispose();
    _inputFocusNode.dispose();
    _composerStatusScrollCtrl.dispose();
    _mentionScrollCtrl.dispose();
    _slashScrollCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit({bool immediate = false}) async {
    final ctrl = widget.controller;
    if (!ctrl.serverStatus.isRunning ||
        ctrl.creatingConversation ||
        ctrl.activeCascadeId != _lastCascadeId ||
        isImeComposing(_inputCtrl.value)) {
      return;
    }
    final text = _inputCtrl.serializedText.trim();
    final staged = List<PendingAttachment>.from(_attachments);
    if (text.isEmpty && staged.isEmpty) return;
    final isBtwCommand = RegExp(
      r'^/btw(?:\s+.*)?$',
      caseSensitive: false,
      dotAll: true,
    ).hasMatch(text);
    if (!isBtwCommand && !ctrl.canSendWithActiveModel) {
      await ctrl.sendMessage(
        text,
        attachments: staged,
        forceImmediate: immediate,
      );
      return;
    }
    ctrl.clearDraft(_lastCascadeId);
    if (isBtwCommand) {
      final question = text.replaceFirst(
        RegExp(r'^/btw(?:\s+)?', caseSensitive: false),
        '',
      );
      final target = ctrl.captureChatDraft();
      if (!await ctrl.askSideQuestion(question, attachments: staged)) {
        ctrl.appendToChatDraft(text, target: target);
        if (staged.isNotEmpty) {
          ctrl.addChatDraftAttachments(target, staged);
        }
      }
      return;
    }
    if (immediate) {
      final sendNow = widget.onSendImmediately;
      if (sendNow != null) {
        await sendNow(text, staged);
      } else {
        await ctrl.sendMessage(
          text,
          attachments: staged,
          forceImmediate: true,
        );
      }
      return;
    }
    await widget.onSend(text, staged);
  }

  Future<void> _pickFolderContext() async {
    final ctrl = widget.controller;
    final target = ctrl.captureChatDraft();
    String? folderPath;
    try {
      final uri = await FilePicker.pickDirectory(
        dialogTitle: translate(ctrl.settings.uiLanguage, 'Add folder to context'),
      );
      if (uri != null) {
        folderPath = fileUriToPath(uri.toString());
      }
    } catch (e, st) {
      if (Platform.isLinux) {
        try {
          folderPath = await _linuxFilePickerChannel.invokeMethod<String>(
            'pickDirectory',
            {'title': translate(ctrl.settings.uiLanguage, 'Add folder to context')},
          );
        } catch (fallbackError, fallbackSt) {
          reportCaughtError('PICK_FOLDER', fallbackError, fallbackSt);
          if (mounted && identical(widget.controller, ctrl)) {
            ctrl.setInAppNotice(context.tr('Could not open folder picker'));
          }
          return;
        }
      } else {
        reportCaughtError('PICK_FOLDER', e, st);
        if (mounted && identical(widget.controller, ctrl)) {
          ctrl.setInAppNotice(context.tr('Could not open folder picker'));
        }
        return;
      }
    }
    if (folderPath != null && folderPath.isNotEmpty) {
      ctrl.appendToChatDraft(
        '${formatMentionPath(fileUriToPath(folderPath))} ',
        target: target,
      );
    }
  }

  void insertInputPrefix(String snippet) {
    final cur = _inputCtrl.serializedText;
    final next = cur.isEmpty || cur.endsWith(' ') || cur.endsWith('\n')
        ? '$cur$snippet'
        : '$cur $snippet';
    if (snippet == '/') {
      _slashOpenedExplicitly = true;
      _slashExplicitPrefix = next.substring(0, next.length - 1);
    }
    _inputCtrl.setSerializedText(next);
    _inputFocusNode.requestFocus();
  }

  Future<void> _pickAttachment() async {
    final ctrl = widget.controller;
    final target = ctrl.captureChatDraft();
    final existing = ctrl.getDraftAttachments(target.cascadeId);
    final seenData = <String>{
      for (final item in existing)
        if (item.base64Data.isNotEmpty) item.base64Data,
    };
    var totalBytes = existing.fold<int>(
      0,
      (sum, att) => sum + estimateBase64DecodedBytes(att.base64Data),
    );
    final paths = <String>[];
    final virtualAttachments = <PendingAttachment>[];
    var skippedTooLarge = 0;
    var skippedTotalLimit = 0;
    var skippedDuplicate = 0;
    var skippedUnreadable = 0;
    try {
      final files = await FilePicker.pickFiles(
        dialogTitle: translate(ctrl.settings.uiLanguage, 'Attach image or file'),
      );
      for (final file in files) {
        final rawPath = file.path;
        final localPath = (rawPath != null && rawPath.isNotEmpty)
            ? rawPath
            : (file.uri.scheme == 'file'
                  ? fileUriToPath(file.uri.toString())
                  : null);
        if (localPath != null && localPath.isNotEmpty) {
          paths.add(localPath);
          continue;
        }
        try {
          final reportedLength = await file.length();
          if (reportedLength != null && reportedLength > kMaxAttachmentBytes) {
            skippedTooLarge++;
            continue;
          }
          if (reportedLength != null &&
              totalBytes + reportedLength > kMaxTotalAttachmentBytes) {
            skippedTotalLimit++;
            continue;
          }
          final bytes = await file.readAsBytes();
          if (bytes.length > kMaxAttachmentBytes) {
            skippedTooLarge++;
            continue;
          }
          if (totalBytes + bytes.length > kMaxTotalAttachmentBytes) {
            skippedTotalLimit++;
            continue;
          }
          final att = await pendingAttachmentFromBytesAsync(
            name: file.name,
            bytes: bytes,
          );
          if (att == null) {
            skippedTooLarge++;
          } else if (!seenData.add(att.base64Data)) {
            skippedDuplicate++;
          } else {
            totalBytes += bytes.length;
            virtualAttachments.add(att);
          }
        } catch (e, st) {
          skippedUnreadable++;
          reportCaughtError('ATTACH_FILE', e, st);
        }
      }
    } catch (e, st) {
      if (Platform.isLinux) {
        try {
          final fallbackPaths = await _linuxFilePickerChannel
              .invokeListMethod<String>(
                'pickFiles',
                {'title': translate(ctrl.settings.uiLanguage, 'Attach image or file'), 'allowMultiple': true},
              );
          if (fallbackPaths != null) {
            paths.addAll(fallbackPaths.where((p) => p.isNotEmpty));
          }
        } catch (fallbackError, fallbackSt) {
          reportCaughtError('PICK_ATTACHMENT', fallbackError, fallbackSt);
          if (mounted && identical(widget.controller, ctrl)) {
            ctrl.setInAppNotice(context.tr('Could not open file picker'));
          }
          return;
        }
      } else {
        reportCaughtError('PICK_ATTACHMENT', e, st);
        if (mounted && identical(widget.controller, ctrl)) {
          ctrl.setInAppNotice(context.tr('Could not open file picker'));
        }
        return;
      }
    }
    if (virtualAttachments.isNotEmpty) {
      ctrl.addChatDraftAttachments(target, virtualAttachments);
    }
    if (paths.isNotEmpty) {
      final result = await _attachFilePaths(
        paths,
        target: target,
        controller: ctrl,
        reportSkipped: false,
      );
      skippedTooLarge += result.skippedTooLarge;
      skippedTotalLimit += result.skippedTotalLimit;
      skippedDuplicate += result.skippedDuplicate;
      skippedUnreadable += result.skippedUnreadable;
    }
    if (mounted && identical(widget.controller, ctrl)) {
      _reportSkippedAttachments(
        ctrl,
        skippedTooLarge: skippedTooLarge,
        skippedTotalLimit: skippedTotalLimit,
        skippedDuplicate: skippedDuplicate,
        skippedUnreadable: skippedUnreadable,
      );
    }
  }

  void _removeAttachment(int index) {
    if (widget.controller.activeCascadeId != _lastCascadeId ||
        index >= _attachments.length) {
      return;
    }
    widget.controller.setDraftAttachments(
      _lastCascadeId,
      List.of(_attachments)..removeAt(index),
    );
  }

  IconData? _resolveInlineCommandIcon(String slashTokenLower) {
    final cmd = allSlashCommands(widget.controller)[slashTokenLower];
    if (cmd == null) return null;
    return slashCommandIcon(cmd);
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    final isEmptyDraft = widget.isEmptyDraft;
    if (!isEmptyDraft) {
      _maybeFetchSuggestedUserInput(ctrl);
    }
    final slashMatches = matchingSlashCommands(
      ctrl,
      _slashDismissed ? '' : _slashQuery,
    );
    final effectiveMentionQuery = _mentionDismissed ? null : _mentionQuery;
    final mentionMatches = matchingMentions(
      ctrl,
      effectiveMentionQuery,
      workspaceFiles: _mentionWorkspaceFiles,
    );
    _lastMentionController = ctrl;
    _lastMentionQuery = effectiveMentionQuery;
    _lastMentionWorkspaceFiles = _mentionWorkspaceFiles;
    _lastMentionWorkspaceFilesLen = _mentionWorkspaceFiles.length;
    _lastMentionMatches = mentionMatches;
    final hasSuggestions = slashMatches.isNotEmpty || mentionMatches.isNotEmpty;
    final hasStatus =
        (!isEmptyDraft && ctrl.showOpenElsewhereBanner) ||
        ctrl.activeIsRunning ||
        ctrl.queuedMessages.isNotEmpty ||
        ctrl.mcpServersNeedingAuth.isNotEmpty;
    final composerShare = hasSuggestions ? 0.6 : (hasStatus ? 0.82 : 1.0);

    return LayoutBuilder(
      builder: (context, constraints) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Flexible(
            child: LayoutBuilder(
              builder: (context, statusConstraints) => SingleChildScrollView(
                controller: _composerStatusScrollCtrl,
                primary: false,
                reverse: true,
                child: _buildComposerStatus(
                  context,
                  ctrl,
                  isEmptyDraft: isEmptyDraft,
                  slashMatches: slashMatches,
                  mentionMatches: mentionMatches,
                  maxSuggestionsHeight: (statusConstraints.maxHeight - 8)
                      .clamp(0, 260)
                      .toDouble(),
                ),
              ),
            ),
          ),
          ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: constraints.maxHeight * composerShare,
            ),
            child: SingleChildScrollView(
              primary: false,
              reverse: true,
              child: _buildComposerCard(
                context,
                ctrl,
                isEmptyDraft: isEmptyDraft,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildComposerStatus(
    BuildContext context,
    AgyController ctrl, {
    required bool isEmptyDraft,
    required List<SlashCommandItem> slashMatches,
    required List<MentionCandidate> mentionMatches,
    required double maxSuggestionsHeight,
  }) {
    final scheme = Theme.of(context).colorScheme;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (ctrl.showOpenElsewhereBanner && !isEmptyDraft)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Material(
              color: scheme.surfaceContainerHigh,
              shape: RoundedRectangleBorder(
                borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
                side: BorderSide(
                  color: scheme.tertiary.withValues(alpha: 0.45),
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                child: Row(
                  children: [
                    Icon(
                      Symbols.warning_rounded,
                      size: 16,
                      color: scheme.tertiary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        context.tr('This conversation is open in another app. Sending messages here may cause conflicts.'),
                        style: Theme.of(context).textTheme.bodySmall
                            ?.copyWith(color: scheme.onSurface),
                      ),
                    ),
                    const SizedBox(width: 8),
                    InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: () => ctrl.reloadActiveConversation(),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 3,
                        ),
                        child: Text(
                          context.tr('Reload'),
                          style: Theme.of(context).textTheme.labelSmall
                              ?.copyWith(
                                color: scheme.primary,
                                fontWeight: FontWeight.w600,
                              ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    InkWell(
                      borderRadius: BorderRadius.circular(999),
                      onTap: ctrl.dismissOpenElsewhereBanner,
                      child: Padding(
                        padding: const EdgeInsets.all(2),
                        child: Icon(
                          Symbols.close_rounded,
                          size: 14,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        McpSignInPrompts(controller: ctrl),
        _buildComposerVerificationPrompt(context, ctrl),
        for (final message in ctrl.queuedMessages)
          buildQueuedMessage(context, ctrl, message),
        if ((ctrl.activeIsRunning &&
                (ctrl.activeGenerating ||
                    ctrl.activeHasExecutionStatus ||
                    ctrl.activeIsCanceling ||
                    ctrl.activeIsCompacting ||
                    ctrl.activeHasRunningSubagents ||
                    ((ctrl.activeBackgroundTaskCount > 0 ||
                            ctrl.activeGoalCount > 0) &&
                        !widget.hasInlineRunningTaskLink))) ||
            (!ctrl.activeIsRunning &&
                ctrl.activeGoalCount > 0 &&
                !widget.hasInlineRunningTaskLink))
          _buildComposerStatusStrip(context, ctrl),
        ComposerVoiceModeBar(controller: ctrl),
        ComposerVoiceStrip(
          controller: ctrl,
          targetKey: 'main',
          onOpenSettings: widget.onOpenSettings,
        ),
        if (_ghostCompletion != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Material(
              color: scheme.surfaceContainerHigh,
              shape: RoundedRectangleBorder(
                borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
                side: BorderSide(
                  color: scheme.primary.withValues(alpha: 0.35),
                ),
              ),
              child: InkWell(
                borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
                onTap: _acceptGhostCompletion,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Symbols.auto_awesome_rounded,
                        size: 14,
                        color: scheme.primary,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          _ghostCompletion!.replacement,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        context.tr('Tab to accept'),
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(
                          color: scheme.primary,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          )
        else if (!_hasInput &&
            !isEmptyDraft &&
            !ctrl.activeIsRunning &&
            _suggestedUserInput != null &&
            !_suggestedUserInput!.isEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Align(
              alignment: Alignment.centerLeft,
              child: ActionChip(
                avatar: Icon(
                  Symbols.lightbulb_rounded,
                  size: 15,
                  color: scheme.primary,
                ),
                label: Text(
                  _suggestedUserInput!.text,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                tooltip: context.tr('Suggested next prompt'),
                onPressed: () {
                  final text = _suggestedUserInput!.text;
                  _inputCtrl.setSerializedText(text);
                  setState(() => _suggestedUserInput = null);
                  _inputFocusNode.requestFocus();
                },
              ),
            ),
          ),
        if (mentionMatches.isNotEmpty)
          MentionSuggestions(
            key: ValueKey((_mentionQuery, _mentionStartOffset)),
            items: mentionMatches,
            selectedIndex: _mentionSelectedIndex,
            maxHeight: maxSuggestionsHeight,
            scrollController: _mentionScrollCtrl,
            onSelected: _applyMention,
            onHoverIndex: (index) {
              if (_mentionSelectedIndex != index) {
                setState(() => _mentionSelectedIndex = index);
              }
            },
          ),
        if (slashMatches.isNotEmpty)
          SlashSuggestions(
            key: ValueKey((_slashQuery, _slashStartOffset)),
            items: slashMatches,
            selectedIndex: _slashSelectedIndex,
            maxHeight: maxSuggestionsHeight,
            scrollController: _slashScrollCtrl,
            onSelected: _applySlashCommand,
            onHoverIndex: (index) {
              if (_slashSelectedIndex != index || !_slashNavigated) {
                setState(() {
                  _slashSelectedIndex = index;
                  _slashNavigated = true;
                });
              }
            },
          ),
      ],
    );
  }

  String? _dismissedVerificationKey;

  Widget _buildComposerVerificationPrompt(
    BuildContext context,
    AgyController ctrl,
  ) {
    // Check both RPC send/start errors (`lastError`, matching Antigravity `Led`/`JYd`)
    // and the latest error step in the active conversation.
    String? sourceKey;
    AccountVerificationInfo? info;
    final lastError = ctrl.lastError;
    if (lastError != null && lastError.isNotEmpty) {
      final parsed = parseAccountVerificationRequired(fallbackText: lastError);
      if (parsed != null) {
        info = parsed;
        sourceKey = 'err:${ctrl.activeCascadeId ?? ''}:$lastError';
      }
    }
    if (info == null) {
      final steps = ctrl.activeSteps;
      for (var i = steps.length - 1; i >= 0; i--) {
        final s = steps[i];
        if (s.kind == ChatStepKind.userInput) break;
        if (s.kind == ChatStepKind.error) {
          final parsed =
              s.verificationRequired ??
              parseAccountVerificationRequired(
                rawMap: s.raw,
                fallbackText: '${s.text}\n${s.codeOrOutput}',
              );
          if (parsed != null) {
            info = parsed;
            sourceKey =
                'step:${ctrl.activeCascadeId ?? ''}:${s.index}:${parsed.validationUrl}';
          }
          break;
        }
      }
    }
    if (info == null || sourceKey == _dismissedVerificationKey) {
      return const SizedBox.shrink();
    }
    final dismissKey = sourceKey;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: VerificationRequiredCard(
        key: const ValueKey('composer_verification_required_card'),
        info: info,
        onDismiss: () {
          setState(() => _dismissedVerificationKey = dismissKey);
          if (lastError != null &&
              parseAccountVerificationRequired(fallbackText: lastError) !=
                  null) {
            ctrl.clearError();
          }
        },
      ),
    );
  }

  Widget _buildComposerStatusStrip(BuildContext context, AgyController ctrl) {
    final scheme = Theme.of(context).colorScheme;
    final bgTasks = ctrl.activeBackgroundTaskCount;
    final activeGoals = ctrl.activeGoalCount;
    final onlyBgOrGoal =
        !ctrl.activeGenerating &&
        !ctrl.activeHasExecutionStatus &&
        !ctrl.activeIsCanceling &&
        !ctrl.activeIsCompacting &&
        (bgTasks > 0 || activeGoals > 0);
    final bgAndGoalParts = <String>[
      if (bgTasks > 0)
        context.tr(
          bgTasks == 1 ? '{0} task running' : '{0} tasks running',
          [bgTasks],
        ),
      if (activeGoals > 0)
        context.tr(
          activeGoals == 1 ? '{0} active goal' : '{0} active goals',
          [activeGoals],
        ),
    ];
    final fallbackText = (!ctrl.activeGenerating && bgAndGoalParts.isNotEmpty)
        ? bgAndGoalParts.join(', ')
        : (!ctrl.activeGenerating && ctrl.activeHasRunningSubagents)
        ? context.tr('Subagent running…')
        : context.tr('Working…');
    final runningModel = onlyBgOrGoal
        ? null
        : ctrl.activeRunningModelLabel?.trim();
    final showRunningModel = runningModel != null && runningModel.isNotEmpty;

    final row = Padding(
      padding: const EdgeInsets.only(left: 10, bottom: 8, right: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (onlyBgOrGoal && bgTasks > 0)
            AgyFourDotSpinner(
              key: const ValueKey('composer_bg_task_spinner'),
              size: 18,
              color: scheme.primary,
            )
          else if (onlyBgOrGoal)
            Icon(
              Symbols.flag_rounded,
              key: const ValueKey('composer_active_goal_icon'),
              size: 17,
              color: scheme.primary,
            )
          else
            const AgyExpressiveLoadingIndicator(
              key: ValueKey('composer_working_indicator'),
              size: 28,
              contained: true,
            ),
          const SizedBox(width: 9),
          Flexible(
            child: ComposerStatusText(
              key: const ValueKey('composer_status_text'),
              fallbackText: fallbackText,
              isCanceling: ctrl.activeIsCanceling,
              executionStatus: ctrl.activeExecutionStatus,
              modelRequestStatus: ctrl.activeModelRequestStatus,
              activeHook: ctrl.activeHook,
              isCheckpointCompacting: ctrl.activeIsCheckpointCompacting,
              maxLines: showRunningModel ? 1 : 2,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
          if (showRunningModel) ...[
            const SizedBox(width: 8),
            Flexible(
              child: RunningModelBadge(
                key: const ValueKey('active_running_model_pill'),
                modelLabel: runningModel,
                tooltip: context.tr('Running on {0}', [runningModel]),
              ),
            ),
          ],
        ],
      ),
    );

    if (onlyBgOrGoal && bgTasks > 0 && widget.onOpenBackgroundTask != null) {
      return Align(
        alignment: Alignment.centerLeft,
        child: InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: () => widget.onOpenBackgroundTask?.call(
            ctrl.activeRunningBackgroundTasks.firstOrNull?.id,
          ),
          child: row,
        ),
      );
    }
    return row;
  }

  Widget _buildComposerCard(
    BuildContext context,
    AgyController ctrl, {
    required bool isEmptyDraft,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final selectedModel = ctrl.selectedModelOption;

    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final dropHighlighted = _isDraggingFiles;

    return ListenableBuilder(
      listenable: _inputFocusNode,
      builder: (context, child) => Material(
        color: scheme.surfaceContainerLow,
        animationDuration: reduceMotion
            ? Duration.zero
            : ExpressiveMotion.durationFast,
        shape: RoundedRectangleBorder(
          borderRadius: ExpressiveShape.radius(ExpressiveShape.largeIncreased),
          side: BorderSide(
            width: dropHighlighted ? 1.8 : 1.0,
            color: (dropHighlighted || _inputFocusNode.hasFocus)
                ? scheme.primary
                : scheme.outlineVariant.withValues(alpha: 0.6),
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: Stack(
          children: [
            child!,
            Positioned.fill(
              child: IgnorePointer(
                child: AnimatedOpacity(
                  key: const ValueKey('composer_drop_overlay'),
                  opacity: dropHighlighted ? 1.0 : 0.0,
                  duration: reduceMotion
                      ? Duration.zero
                      : ExpressiveMotion.durationSnappy,
                  curve: ExpressiveMotion.emphasizedDecelerate,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [
                          scheme.primary.withValues(alpha: 0.16),
                          scheme.primaryContainer.withValues(alpha: 0.28),
                        ],
                      ),
                    ),
                    child: Center(
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: scheme.surfaceContainerHigh.withValues(
                            alpha: 0.88,
                          ),
                          borderRadius: ExpressiveShape.radius(
                            ExpressiveShape.full,
                          ),
                          border: Border.all(
                            color: scheme.primary.withValues(alpha: 0.35),
                          ),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 7,
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Symbols.image_rounded,
                                size: 17,
                                color: scheme.onSurface,
                              ),
                              const SizedBox(width: 8),
                              Text(
                                context.tr('Upload to Agent'),
                                style: Theme.of(context).textTheme.labelLarge
                                    ?.copyWith(
                                      color: scheme.onSurface,
                                      fontWeight: FontWeight.w600,
                                    ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 10, 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (isEmptyDraft) ...[
              _buildDraftTargetBar(context, ctrl),
              Divider(
                height: 12,
                color: scheme.outlineVariant.withValues(alpha: 0.55),
              ),
            ],
            if (_attachments.isNotEmpty) ...[
              ComposerAttachments(
                attachments: _attachments,
                onRemove: _removeAttachment,
                onPreview: _openAttachmentImagePreview,
              ),
              const SizedBox(height: 10),
            ],
            Actions(
              actions: <Type, Action<Intent>>{
                PasteTextIntent: CallbackAction<PasteTextIntent>(
                  onInvoke: (intent) {
                    _triggerPaste();
                    return null;
                  },
                ),
              },
              child: ComposerInput(
                controller: _inputCtrl,
                focusNode: _inputFocusNode,
                enabled: true,
              ),
            ),
            const SizedBox(height: 8),
            LayoutBuilder(
              builder: (context, constraints) {
                final labelWidth =
                    MediaQuery.textScalerOf(context).scale(12) / 12;
                final compact = constraints.maxWidth < 460 + 90 * labelWidth;
                final caps = ctrl.activeCapabilities;
                return Row(
                  children: [
                    Expanded(
                      child: Wrap(
                        spacing: 4,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          AddContextButton(
                            enabled: ctrl.serverStatus.isRunning,
                            onPickFiles: _pickAttachment,
                            onPickFolder: caps.localPaths
                                ? _pickFolderContext
                                : null,
                            onInsertMention: () => insertInputPrefix('@'),
                            onInsertAction: () => insertInputPrefix('/'),
                            onInsertBrowser: caps.browserSubagent
                                ? () => insertInputPrefix('/browser ')
                                : null,
                            onSetupDrive: caps.connectors
                                ? () => widget.onOpenPlugins()
                                : null,
                          ),
                          ModelPickerButton(
                            compact: compact,
                            models: ctrl.activeModels,
                            selected: selectedModel,
                            quotaGroups: ctrl.quotaGroups,
                            planName: ctrl.authStatus.planName,
                            refreshingQuota: ctrl.refreshingQuota,
                            modelModes: ctrl.modelModes,
                            activeModelModeId: ctrl.activeModelModeId,
                            onSelectModelMode: (mode) =>
                                ctrl.selectModelMode(mode),
                            lockReason: ctrl.activeModelSelectorLock?.reason,
                            lockedModelLabel:
                                ctrl.activeModelSelectorLock?.modelLabel,
                            orchestratorExecutor: caps.orchestratorModels
                                ? ctrl.activeOrchestratorExecutor
                                : null,
                            onSelectOrchestratorExecutor:
                                caps.orchestratorModels
                                ? (exec) =>
                                      ctrl.selectOrchestratorExecutor(exec)
                                : null,
                            bestOfNEnabled: ctrl.activeBestOfNEnabled,
                            bestOfNModels: ctrl.activeBestOfNModels,
                            onToggleBestOfN: ctrl.setBestOfNEnabled,
                            onToggleBestOfNModel: ctrl.toggleBestOfNModel,
                            emptyLabel:
                                (ctrl.serverStatus.isRunning &&
                                    ctrl.authChecked &&
                                    !ctrl.authStatus.hasValidAuth &&
                                    !ctrl.loginInProgress)
                                ? context.tr('Sign in to load models')
                                : context.tr('Loading models…'),
                            onEmptyTap:
                                (ctrl.serverStatus.isRunning &&
                                    ctrl.authChecked &&
                                    !ctrl.authStatus.hasValidAuth &&
                                    !ctrl.loginInProgress)
                                ? () => ctrl.startLogin(
                                    loginHintEmail:
                                        ctrl.activeAccount.email.isNotEmpty
                                        ? ctrl.activeAccount.email
                                        : null,
                                  )
                                : null,
                            onSelected: ctrl.selectModel,
                            onRefreshQuota: () {
                              ctrl.refreshQuota(forceRefresh: true);
                              ctrl.refreshModels();
                            },
                          ),
                          PermissionPickerButton(
                            compact: compact,
                            effectivePreset: ctrl.effectivePermissionPreset,
                            globalPreset: ctrl.globalPermissionPreset,
                            onSelected: ctrl.setPermissionPreset,
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    if (caps.voice) ...[
                      ComposerVoiceButton(
                        controller: ctrl,
                        targetKey: 'main',
                        enabled: ctrl.serverStatus.isRunning,
                      ),
                      const SizedBox(width: 6),
                    ],
                    ListenableBuilder(
                      listenable: ctrl.voiceChanges,
                      builder: (context, _) => ComposerSendButton(
                        generating: ctrl.activeGenerating,
                        hasBackgroundWork:
                            ctrl.activeBackgroundTaskCount > 0 ||
                            ctrl.activeHasRunningSubagents,
                        hasContent: _hasInput || _attachments.isNotEmpty,
                        sendImmediately:
                            ctrl.settings.queuedMessageDelivery == 'immediate',
                        useCtrlEnter: ctrl.settings.sendKeyMode == 'ctrl_enter',
                        queuedCount: ctrl.queuedMessages.length,
                        blockedByFailedMessage: ctrl.queuedMessages.any(
                          (m) => m.error != null,
                        ),
                        showVoiceModeButton:
                            caps.voice && ctrl.supportsVoiceMode,
                        voiceModeActive: ctrl.isVoiceModeActive,
                        voiceModeEnabled:
                            ctrl.serverStatus.isRunning &&
                            !ctrl.creatingConversation,
                        onToggleVoiceMode: () =>
                            unawaited(ctrl.toggleVoiceMode()),
                        onCancel: ctrl.cancelActiveCascade,
                        onSubmit:
                            ctrl.serverStatus.isRunning &&
                                !ctrl.creatingConversation
                            ? () => _submit()
                            : null,
                        onSubmitImmediately:
                            ctrl.serverStatus.isRunning &&
                                !ctrl.creatingConversation
                            ? () => _submit(immediate: true)
                            : null,
                      ),
                    ),
                  ],
                );
              },
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDraftTargetBar(BuildContext context, AgyController ctrl) {
    final draftProj = ctrl.draftProject;
    final branch = ctrl.vcsState.currentRef;
    final draftRepoPath =
        draftProj != null &&
            !draftProj.isCloud &&
            !ctrl.isCloudMode &&
            ctrl.activeRemote == null &&
            draftProj.workspaceUris.isNotEmpty
        ? fileUriToPath(draftProj.workspaceUris.first)
        : '';
    final activeWsUri = ctrl.settings.activeWorkspaceUri;
    final activeRepoPath = (activeWsUri != null && activeWsUri.isNotEmpty)
        ? fileUriToPath(activeWsUri)
        : '';
    final matchesLocalRepo =
        draftRepoPath.isNotEmpty &&
        activeRepoPath.isNotEmpty &&
        WorkspaceController.fileKey(draftRepoPath) ==
            WorkspaceController.fileKey(activeRepoPath);

    return Wrap(
      spacing: 4,
      runSpacing: 4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        EnvironmentPickerButton(
          isCloud: ctrl.isCloudMode,
          cloudAvailable:
              ctrl.cloudAvailable && ctrl.cloudUnavailableReason == null,
          cloudUnavailableReason: ctrl.cloudUnavailableReason,
          activeSshRemote: ctrl.activeRemote,
          connectedSshRemotes: ctrl.connectedRemotes,
          availableSshRemotes: ctrl.availableRemotes,
          connectingSsh: ctrl.isConnectingRemote,
          onSelected: ctrl.setExecutionMode,
          onSelectSshRemote: (rid) => unawaited(ctrl.selectRemoteHost(rid)),
          onQuickConnectSsh: (desc) => unawaited(
            showSshHostConnectDialog(
              context,
              ctrl,
              initialHost: desc.hostTarget,
              autoConnect: true,
            ),
          ),
          onConnectSshHost: () =>
              unawaited(showSshHostConnectDialog(context, ctrl)),
          onDisconnectSshRemote: (rid) => unawaited(ctrl.disconnectRemote(rid)),
        ),
        ProjectPickerButton(
          projects: ctrl.visibleProjects,
          selected: draftProj,
          onSelected: ctrl.setDraftProject,
          onCreateNewProject: _createProjectFromPicker,
        ),
        if (draftProj != null && matchesLocalRepo && branch.isNotEmpty)
          DraftBranchPicker(
            controller: ctrl,
            branch: branch,
            projectId: draftProj.id,
            repoPath: draftRepoPath,
          ),
      ],
    );
  }

  Future<void> _createProjectFromPicker() async {
    final ctrl = widget.controller;
    final outcome = await showCreateProjectDialog(
      context: context,
      controller: ctrl,
      initialRemote: ctrl.isCloudMode,
    );
    if (!mounted || outcome == null) return;
    if (outcome.skipped) {
      ctrl.setDraftProject(null);
    }
  }

  Future<void> _openAttachmentImagePreview(
    BuildContext context,
    PendingAttachment att,
  ) async {
    final bytes = decodeAttachmentBase64Cached(att);
    if (bytes == null || !context.mounted) return;
    await showImageLightboxDialog(context, title: att.name, bytes: bytes);
  }
}

/// Compact branch label in the draft target bar that opens a menu to switch
/// the current Git branch of the selected project.
class DraftBranchPicker extends StatefulWidget {
  const DraftBranchPicker({
    super.key,
    required this.controller,
    required this.branch,
    this.projectId,
    this.repoPath,
  });

  final AgyController controller;
  final String branch;
  final String? projectId;
  final String? repoPath;

  @override
  State<DraftBranchPicker> createState() => _DraftBranchPickerState();
}

class _DraftBranchPickerState extends State<DraftBranchPicker> {
  List<({String name, bool isCurrent})> _branches = const [];
  bool _loading = false;
  bool _switching = false;
  int _request = 0;

  @override
  void didUpdateWidget(covariant DraftBranchPicker oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller ||
        oldWidget.projectId != widget.projectId ||
        oldWidget.repoPath != widget.repoPath) {
      _request++;
      _branches = const [];
      _loading = false;
      _switching = false;
    }
  }

  Future<void> _load() async {
    final expectedRepo = widget.repoPath;
    final request = ++_request;
    setState(() => _loading = true);
    List<({String name, bool isCurrent})> branches = const [];
    try {
      branches = expectedRepo != null && expectedRepo.isNotEmpty
          ? await widget.controller.gitListBranchesForRepo(expectedRepo)
          : await widget.controller.gitListBranches();
    } catch (error, stack) {
      reportCaughtError('DRAFT_BRANCHES', error, stack);
    }
    if (!mounted || request != _request || widget.repoPath != expectedRepo) {
      return;
    }
    setState(() {
      _branches = branches;
      _loading = false;
    });
  }

  Future<void> _checkout(String name) async {
    if (_switching || name == widget.branch) return;
    final ctrl = widget.controller;
    final expectedRepo = widget.repoPath;
    final request = _request;
    setState(() => _switching = true);
    ({bool ok, String output}) result = (ok: false, output: '');
    try {
      result = expectedRepo != null && expectedRepo.isNotEmpty
          ? await ctrl.gitCheckoutBranchForRepo(name, expectedRepo)
          : await ctrl.gitCheckoutBranch(name);
    } catch (error, stack) {
      reportCaughtError('DRAFT_BRANCH_CHECKOUT', error, stack);
    }
    if (!mounted || request != _request) return;
    setState(() => _switching = false);
    if (!result.ok) {
      final output = result.output.trim();
      ctrl.setInAppNotice(
        output.isEmpty ? context.tr('Could not switch branch') : output,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final labelStyle = Theme.of(context).textTheme.labelSmall
        ?.copyWith(color: scheme.onSurfaceVariant);
    return MenuAnchor(
      onOpen: () => unawaited(_load()),
      style: const MenuStyle(
        maximumSize: WidgetStatePropertyAll(Size(280, 360)),
      ),
      menuChildren: [
        if (_loading && _branches.isEmpty)
          const Padding(
            padding: EdgeInsets.all(12),
            child: SizedBox.square(
              dimension: 16,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                padding: EdgeInsets.zero,
              ),
            ),
          )
        else if (_branches.isEmpty)
          MenuItemButton(child: Text(context.tr('No branches')))
        else
          for (final b in _branches)
            MenuItemButton(
              leadingIcon: Icon(
                b.isCurrent ? Symbols.check_rounded : Symbols.account_tree_rounded,
                size: 15,
              ),
              onPressed: b.isCurrent ? null : () => unawaited(_checkout(b.name)),
              child: Text(b.name, maxLines: 1, overflow: TextOverflow.ellipsis),
            ),
      ],
      builder: (context, menu, _) => Tooltip(
        message: context.tr('Switch branch'),
        child: InkWell(
          key: const ValueKey('draft_branch_picker'),
          borderRadius: BorderRadius.circular(6),
          onTap: _switching
              ? null
              : () => menu.isOpen ? menu.close() : menu.open(),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Symbols.account_tree_rounded,
                  size: 13.5,
                  color: scheme.onSurfaceVariant,
                ),
                const SizedBox(width: 4),
                Flexible(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 144),
                    child: Text(
                      widget.branch,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: labelStyle,
                    ),
                  ),
                ),
                Icon(
                  Symbols.arrow_drop_down_rounded,
                  size: 16,
                  color: scheme.onSurfaceVariant,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
