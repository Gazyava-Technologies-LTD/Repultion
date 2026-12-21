import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:kequi/kequi.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../core/agy_controller.dart';
import '../../core/diag_reporter.dart';
import '../../core/models.dart';
import '../theme.dart' show agyFieldDecoration, kCodeFontFamily;
import '../widgets/agy_animated_size.dart';
import '../widgets/agy_search_field.dart';
import '../widgets/chat_composer_shortcuts.dart';
import '../widgets/chat_step_card.dart';
import '../widgets/chat_timeline_view.dart';
import '../widgets/code_syntax.dart';
import '../widgets/composer_popovers.dart';
import '../widgets/conversation_delete_dialog.dart';
import '../widgets/create_project_dialog.dart';
import '../widgets/file_icon.dart';
import '../widgets/plugin_chat_widgets.dart';
import '../widgets/model_picker_popover.dart';
import '../widgets/permission_picker_popover.dart';
import '../widgets/work_steps_group.dart';
import 'inspector_panel.dart';

/// Conversation timeline and composer, including the new-draft welcome screen.
class ChatPage extends StatefulWidget {
  const ChatPage({
    super.key,
    required this.controller,
    required this.sidebarCollapsed,
    required this.onToggleSidebar,
    required this.inspectorOpen,
    required this.inspectorTab,
    required this.onOpenInspectorTab,
    this.onOpenReviewFile,
    this.onOpenPlugins,
    this.onOpenCustomization,
    this.onOpenSidecar,
    this.onOpenConversation,
    this.onOpenMcpAppInSidePane,
  });

  final AgyController controller;
  final bool sidebarCollapsed;
  final VoidCallback onToggleSidebar;
  final bool inspectorOpen;
  final InspectorTab inspectorTab;
  final ValueChanged<InspectorTab> onOpenInspectorTab;
  final ValueChanged<String>? onOpenReviewFile;
  final VoidCallback? onOpenPlugins;
  final ValueChanged<String>? onOpenCustomization;
  final void Function(String sidecarId, String viewPath)? onOpenSidecar;
  final ValueChanged<String>? onOpenConversation;
  final OpenMcpAppCallback? onOpenMcpAppInSidePane;

  @override
  State<ChatPage> createState() => _ChatPageHostState();
}

class _ChatPageHostState extends State<ChatPage> {
  // The shell still listens to the shared conversation slice.
  _ChatPageContent? _content;

  @override
  void didUpdateWidget(covariant ChatPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller ||
        oldWidget.sidebarCollapsed != widget.sidebarCollapsed ||
        oldWidget.inspectorOpen != widget.inspectorOpen ||
        oldWidget.inspectorTab != widget.inspectorTab) {
      _content = null;
    }
  }

  @override
  Widget build(BuildContext context) => _content ??= _ChatPageContent(
    controller: widget.controller,
    currentPage: () => widget,
  );
}

class _ChatPageContent extends StatefulWidget {
  const _ChatPageContent({required this.controller, required this.currentPage});

  final AgyController controller;
  final ChatPage Function() currentPage;

  @override
  State<_ChatPageContent> createState() => _ChatPageState();
}

class _ChatPageState extends State<_ChatPageContent> {
  ChatPage get _page => widget.currentPage();
  late final _ComposerTextEditingController _inputCtrl =
      _ComposerTextEditingController(
        resolveCommandIcon: _resolveInlineCommandIcon,
      );
  final TextEditingController _chatSearchCtrl = TextEditingController();
  final FocusNode _chatSearchFocusNode = FocusNode();
  FocusNode? _focusBeforeChatSearch;
  bool _chatSearchOpen = false;
  String _chatSearchQuery = '';
  late final FocusNode _inputFocusNode;
  final _scrollCtrl = SmoothScrollController(keepScrollOffset: false);
  final _composerStatusScrollCtrl = ScrollController(keepScrollOffset: false);
  final _mentionScrollCtrl = ScrollController(keepScrollOffset: false);
  final _slashScrollCtrl = ScrollController(keepScrollOffset: false);
  final List<PendingAttachment> _attachments = [];
  String _slashQuery = '';
  int _slashStartOffset = -1;
  int _slashSelectedIndex = 0;
  bool _slashDismissed = false;
  String? _mentionQuery; // non-null when typing @...
  int _mentionStartOffset = -1;
  int _mentionSelectedIndex = 0;
  bool _mentionDismissed = false;
  bool _hasInput = false;
  String? _lastCascadeId;
  late int _lastNewDraftRevision;
  bool _syncingDraft = false;
  final _showScrollToBottom = ValueNotifier<bool>(false);
  int _conversationSelectionRevision = 0;
  int _userScrollRevision = 0;
  final Set<int> _expandedTurnChangeSteps = {};
  List<ChatStep>? _cachedTimelineSteps;
  List<ChatTimelineEntry> _cachedTimelineEntries = const [];
  Map<ChatTimelineEntry, String> _timelineIds = const {};
  final _stepSearchFields = Expando<List<String>>();
  final _entrySearchFields = Expando<List<String>>();
  List<ChatStep>? _turnChangeSteps;
  Map<int, _TurnChanges> _turnChangesByStep = const {};
  static final _changeStatPattern = RegExp(r'\+(\d+)\s*-(\d+)');

  static const List<SlashCommandItem> _builtinSlashCommands = [
    SlashCommandItem(
      name: '/btw',
      title: 'btw',
      description: 'Ask a quick question without interrupting the main conversation.',
      category: 'builtin',
    ),
    SlashCommandItem(
      name: '/goal',
      title: 'goal',
      description: 'Run until the specified goal is completely finished.',
      category: 'builtin',
    ),
    SlashCommandItem(
      name: '/plan',
      title: 'plan',
      description: 'Conduct structured planning and create an implementation plan before editing.',
      category: 'builtin',
    ),
    SlashCommandItem(
      name: '/compact',
      title: 'compact',
      description: 'Summarize conversation history into a checkpoint to free up context window.',
      category: 'builtin',
    ),
    SlashCommandItem(
      name: '/grill-me',
      title: 'grill-me',
      description: 'Interview you step by step to resolve design decisions before starting.',
      category: 'builtin',
    ),
    SlashCommandItem(
      name: '/learn',
      title: 'learn',
      description: 'Turn corrections and fixes from this session into persistent rules and skills.',
      category: 'builtin',
    ),
    SlashCommandItem(
      name: '/boost',
      title: 'boost',
      description: 'Solve complex tasks through deep multi-agent reasoning loops.',
      category: 'builtin',
    ),
    SlashCommandItem(
      name: '/browser',
      title: 'browser',
      description: 'Delegate web browsing, UI verification, and debugging to the browser subagent.',
      category: 'builtin',
    ),
    SlashCommandItem(
      name: '/schedule',
      title: 'schedule',
      description: 'Set a one-shot timer or recurring cron schedule within this conversation.',
      category: 'builtin',
    ),
    SlashCommandItem(
      name: '/automation',
      title: 'automation',
      description: 'Design, create, or troubleshoot a scheduled background automation.',
      category: 'builtin',
    ),
    SlashCommandItem(
      name: '/swarm',
      title: 'swarm',
      description: 'Run a swarm of parallel agents coordinating on a shared message board.',
      category: 'builtin',
    ),
    SlashCommandItem(
      name: '/teamwork',
      title: 'teamwork',
      description: 'Deploy a collaborative multi-agent team for large projects.',
      category: 'builtin',
    ),
    SlashCommandItem(
      name: '/run-workflow',
      title: 'run-workflow',
      description: 'Orchestrate parallel and staged agents via a Python workflow script.',
      category: 'builtin',
    ),
    SlashCommandItem(
      name: '/generative_ui',
      title: 'generative_ui',
      description: 'Render interactive HTML widgets, diagrams, and visualizations.',
      category: 'builtin',
    ),
    SlashCommandItem(
      name: '/agy-customizations',
      title: 'agy-customizations',
      description: 'Create, fix, or explain rules, skills, plugins, hooks, and MCP configs.',
      category: 'builtin',
    ),
    SlashCommandItem(
      name: '/plugin',
      title: 'plugin',
      description: 'Manage, enable, disable, install, or author Antigravity plugins.',
      category: 'builtin',
    ),
    SlashCommandItem(
      name: '/theme',
      title: 'theme',
      description: 'Create, customize, or apply a UI theme plugin.',
      category: 'builtin',
    ),
    SlashCommandItem(
      name: '/antigravity-guide',
      title: 'antigravity-guide',
      description: 'Ask how to use, configure, or troubleshoot Google Antigravity.',
      category: 'builtin',
    ),
  ];

  static const MethodChannel _dropChannel = MethodChannel('agy_client/drop');

  @override
  void initState() {
    super.initState();
    final ctrl = widget.controller;
    _lastCascadeId = ctrl.activeCascadeId;
    _lastNewDraftRevision = ctrl.newDraftRevision;
    final savedText = ctrl.getDraftText(_lastCascadeId);
    _inputCtrl.value = TextEditingValue(
      text: savedText,
      selection: TextSelection.collapsed(offset: savedText.length),
    );
    _hasInput = savedText.trim().isNotEmpty;
    _attachments.addAll(ctrl.getDraftAttachments(_lastCascadeId));
    _inputCtrl.addListener(_onInputChanged);
    _scrollCtrl.addListener(_onScrollChanged);
    _inputFocusNode = FocusNode(onKeyEvent: _handleInputKeyEvent);
    ctrl.mainConversationChanges.addListener(_syncDraft);
    ctrl.draftChanges.addListener(_syncDraft);
    _dropChannel.setMethodCallHandler(_handleNativeDrop);
  }

  @override
  void didUpdateWidget(covariant _ChatPageContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller == widget.controller) return;
    oldWidget.controller.mainConversationChanges.removeListener(_syncDraft);
    oldWidget.controller.draftChanges.removeListener(_syncDraft);
    widget.controller.mainConversationChanges.addListener(_syncDraft);
    widget.controller.draftChanges.addListener(_syncDraft);
    _conversationSelectionRevision++;
    _showScrollToBottom.value = false;
    _clearTimelineCache();
    _syncDraft();
  }

  void _syncDraft() {
    final ctrl = widget.controller;
    final id = ctrl.activeCascadeId;
    final revision = ctrl.newDraftRevision;
    final changedConversation = id != _lastCascadeId ||
        (id == null && revision != _lastNewDraftRevision);
    _lastCascadeId = id;
    _lastNewDraftRevision = revision;
    if (changedConversation) {
      _conversationSelectionRevision++;
      _clearTimelineCache();
      _showScrollToBottom.value = false;
      _focusBeforeChatSearch = null;
      setState(() {
        _chatSearchOpen = false;
        _chatSearchQuery = '';
      });
      _chatSearchCtrl.clear();
    }
    final text = ctrl.getDraftText(id);
    if (text != _inputCtrl.text) {
      final selection = _inputCtrl.selection;
      final keepSelection = !changedConversation &&
          text.startsWith(_inputCtrl.text) &&
          selection.isValid &&
          selection.end <= text.length;
      _syncingDraft = true;
      try {
        _inputCtrl.value = TextEditingValue(
          text: text,
          selection: keepSelection
              ? selection
              : TextSelection.collapsed(offset: text.length),
        );
      } finally {
        _syncingDraft = false;
      }
    }
    final attachments = ctrl.getDraftAttachments(id);
    if (!listEquals(_attachments, attachments)) {
      setState(() {
        _attachments
          ..clear()
          ..addAll(attachments);
      });
    }
  }

  Future<void> _handleNativeDrop(MethodCall call) async {
    if (call.method != 'onFilesDropped') return;
    final raw = call.arguments;
    if (raw is! List) return;
    final ctrl = widget.controller;
    final draft = ctrl.captureChatDraft();
    final cascadeId = ctrl.activeCascadeId;
    final filePaths = <String>[];
    final folderMentions = StringBuffer();
    for (final item in raw) {
      final path = item?.toString().trim() ?? '';
      if (path.isEmpty) continue;
      final type = await FileSystemEntity.type(path);
      if (!mounted || !identical(widget.controller, ctrl)) return;
      if (type == FileSystemEntityType.directory) {
        folderMentions.write('@$path ');
      } else if (type == FileSystemEntityType.file) {
        filePaths.add(path);
      }
    }
    if (folderMentions.isNotEmpty &&
        ctrl.appendToChatDraft(folderMentions.toString(), target: draft) &&
        ctrl.activeCascadeId == cascadeId) {
      _inputFocusNode.requestFocus();
    }
    if (filePaths.isNotEmpty) {
      final attachments = await readPendingAttachmentsFromPaths(filePaths);
      if (!mounted || !identical(widget.controller, ctrl)) return;
      ctrl.addChatDraftAttachments(draft, attachments);
    }
  }

  void _onScrollChanged() {
    if (_scrollCtrl.positions.length != 1) return;
    _showScrollToBottom.value = _scrollCtrl.offset > 220;
  }

  void _scrollToBottom() {
    if (_scrollCtrl.positions.length != 1 || _scrollCtrl.isThumbDragActive) {
      return;
    }
    if (!MediaQuery.disableAnimationsOf(context)) {
      _scrollCtrl.animateTo(
        0.0,
        duration: const Duration(milliseconds: 240),
        curve: Curves.easeOutCubic,
      );
    } else {
      _scrollCtrl.jumpTo(0.0);
    }
  }

  KeyEventResult _handleInputKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }

    final isKeyDown = event is KeyDownEvent;
    final isEnterKey = event.logicalKey == LogicalKeyboardKey.enter ||
        event.logicalKey == LogicalKeyboardKey.numpadEnter;
    final keyboard = HardwareKeyboard.instance;
    final isCtrlOrMeta = keyboard.isControlPressed || keyboard.isMetaPressed;
    final isPlainEnter =
        isKeyDown && isEnterKey && !isCtrlOrMeta && !keyboard.isShiftPressed;

    // Native Ctrl+V / Cmd+V paste for screenshots (CF_DIB / PNG) & Explorer files (CF_HDROP).
    if (isKeyDown && isCtrlOrMeta && event.logicalKey == LogicalKeyboardKey.keyV) {
      final clip = widget.controller.readClipboardMediaSync();
      final kind = clip['kind']?.toString() ?? 'none';
      if (kind == 'image') {
        final b64 = clip['base64Data']?.toString() ?? '';
        final mime = clip['mimeType']?.toString() ?? 'image/png';
        if (b64.isNotEmpty) {
          final ts = DateTime.now().millisecondsSinceEpoch;
          setState(() {
            _attachments.add(PendingAttachment(
              name: 'pasted_image_$ts.png',
              mimeType: mime,
              base64Data: b64,
            ));
          });
          widget.controller.setDraftAttachments(
            widget.controller.activeCascadeId,
            _attachments,
          );
          return KeyEventResult.handled;
        }
      } else if (kind == 'files') {
        final rawPaths = clip['paths'] as List<dynamic>? ?? const [];
        final paths = rawPaths.map((e) => e.toString()).where((s) => s.isNotEmpty).toList();
        if (paths.isNotEmpty) {
          _attachFilePaths(paths);
          return KeyEventResult.handled;
        }
      }
      return KeyEventResult.ignored;
    }

    if (isImeComposing(_inputCtrl.value)) {
      return KeyEventResult.ignored;
    }

    // Keyboard navigation when the @ mention popover is open.
    final mentionMatches = _matchingMentions(widget.controller);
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
    final slashMatches = _matchingSlashCommands(widget.controller);
    if (slashMatches.isNotEmpty) {
      if (event.logicalKey == LogicalKeyboardKey.arrowDown ||
          event.logicalKey == LogicalKeyboardKey.arrowUp) {
        final direction = event.logicalKey == LogicalKeyboardKey.arrowDown
            ? 1
            : -1;
        setState(() {
          _slashSelectedIndex =
              (_slashSelectedIndex + direction) % slashMatches.length;
        });
        _revealSuggestion(_slashScrollCtrl, _slashSelectedIndex);
        return KeyEventResult.handled;
      }
      if (isKeyDown && event.logicalKey == LogicalKeyboardKey.escape) {
        setState(() => _slashDismissed = true);
        return KeyEventResult.handled;
      }
      if (isKeyDown && event.logicalKey == LogicalKeyboardKey.tab) {
        final chosen =
            slashMatches[_slashSelectedIndex.clamp(0, slashMatches.length - 1)];
        _applySlashCommand(chosen);
        return KeyEventResult.handled;
      }
      if (isPlainEnter) {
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

    if (isChatSendKey(
      event,
      widget.controller.settings.sendKeyMode,
      value: _inputCtrl.value,
    )) {
      _submit();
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
    final rowHeight = _suggestionRowHeight(context);
    final top = _suggestionListPadding + index * rowHeight;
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

  Future<void> _attachFilePaths(
    List<String> paths, {
    ChatDraftTarget? target,
    AgyController? controller,
  }) async {
    final ctrl = controller ?? widget.controller;
    final draft = target ?? ctrl.captureChatDraft();
    final added = await readPendingAttachmentsFromPaths(paths);
    ctrl.addChatDraftAttachments(draft, added);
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
    });
    _inputFocusNode.requestFocus();
  }

  void _applyMention(_MentionCandidate item) {
    final text = _inputCtrl.text;
    final cursor = _inputCtrl.selection.baseOffset.clamp(0, text.length);
    final start = _mentionStartOffset >= 0 && _mentionStartOffset <= cursor
        ? _mentionStartOffset
        : cursor;
    final replacement = '${item.insertText} ';
    final next = text.replaceRange(start, cursor, replacement);
    _inputCtrl.text = next;
    _inputCtrl.selection = TextSelection.collapsed(
      offset: start + replacement.length,
    );
    setState(() {
      _mentionQuery = null;
      _mentionStartOffset = -1;
      _mentionSelectedIndex = 0;
      _mentionDismissed = false;
    });
    _inputFocusNode.requestFocus();
  }

  void _onInputChanged() {
    final text = _inputCtrl.text;
    if (!_syncingDraft) widget.controller.setDraftText(_lastCascadeId, text);
    final nextHasInput = text.trim().isNotEmpty;
    final rawCursor = _inputCtrl.selection.baseOffset;
    final cursor = rawCursor >= 0 ? rawCursor.clamp(0, text.length) : text.length;

    // Detect active /command token at cursor anywhere in the input
    // (preceded by start-of-string or whitespace).
    var next = '';
    var nextSlashStart = -1;
    if (cursor >= 1 && cursor <= text.length) {
      final before = text.substring(0, cursor);
      final sm = RegExp(r'(?:^|\s)/([^\s/]*)$').firstMatch(before);
      if (sm != null) {
        next = '/${(sm.group(1) ?? '').toLowerCase()}';
        nextSlashStart = before.lastIndexOf('/');
      }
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

    if (next != _slashQuery ||
        nextSlashStart != _slashStartOffset ||
        nextMention != _mentionQuery ||
        nextMentionStart != _mentionStartOffset ||
        nextHasInput != _hasInput) {
      if (next != _slashQuery ||
          nextSlashStart != _slashStartOffset ||
          nextMention != _mentionQuery ||
          nextMentionStart != _mentionStartOffset) {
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
        }
        if (nextMention != _mentionQuery ||
            nextMentionStart != _mentionStartOffset) {
          _mentionQuery = nextMention;
          _mentionStartOffset = nextMentionStart;
          _mentionSelectedIndex = 0;
          _mentionDismissed = false;
        }
        _hasInput = nextHasInput;
      });
    }
  }

  List<_MentionCandidate> _matchingMentions(AgyController ctrl) {
    final q = _mentionQuery;
    if (q == null || _mentionDismissed) return const [];
    final items = <_MentionCandidate>[];

    // 0. Context providers: @terminal, @git, @symbol
    final activeTerm = ctrl.activeTerminal;
    final termSnippet = activeTerm != null && activeTerm.output.trim().isNotEmpty
        ? activeTerm.output.trim().split('\n').reversed.take(40).toList().reversed.join('\n')
        : '';
    items.add(_MentionCandidate(
      category: 'Context',
      label: 'terminal',
      subtitle: activeTerm != null
          ? 'Active terminal (${activeTerm.title}) output'
          : 'Include active terminal output',
      insertText: termSnippet.isNotEmpty
          ? '```terminal\n$termSnippet\n```'
          : '@terminal',
      icon: Icons.terminal_rounded,
    ));
    final vcs = ctrl.vcsState;
    final gitSummary = vcs.currentRef.isNotEmpty
        ? 'Branch: ${vcs.currentRef} (staged: ${vcs.stagedChanges.length}, modified: ${vcs.workingChanges.length})'
        : 'Current git status & branch';
    items.add(_MentionCandidate(
      category: 'Context',
      label: 'git',
      subtitle: gitSummary,
      insertText: vcs.currentRef.isNotEmpty
          ? '@git (${vcs.currentRef}: ${[...vcs.stagedChanges, ...vcs.workingChanges].map((c) => c.path).take(15).join(', ')})'
          : '@git',
      icon: Icons.account_tree_rounded,
    ));
    items.add(_MentionCandidate(
      category: 'Context',
      label: 'symbol',
      subtitle: 'Reference a class/function symbol in workspace',
      insertText: '@symbol:',
      icon: Icons.data_object_rounded,
    ));
    // Surface matching symbols from currently opened file when typing @symbol or any identifier.
    if (ctrl.openedFileUri != null && ctrl.openedFileContent.isNotEmpty) {
      final symRe = RegExp(
        r'^\s*(?:pub\s+)?(?:abstract\s+)?(?:class|enum|struct|trait|fn|func|def|interface|type)\s+([A-Za-z_][A-Za-z0-9_]*)',
        multiLine: true,
      );
      final fsPath = fileUriToPath(ctrl.openedFileUri!);
      final lines = ctrl.openedFileContent.split('\n');
      var addedSyms = 0;
      for (var li = 0; li < lines.length && addedSyms < 12; li++) {
        final m = symRe.firstMatch(lines[li]);
        if (m != null) {
          final symName = m.group(1)!;
          items.add(_MentionCandidate(
            category: 'Symbol',
            label: symName,
            subtitle: '${p.basename(fsPath)}:${li + 1}',
            insertText: '@$fsPath#L${li + 1} $symName',
            icon: Icons.data_object_rounded,
          ));
          addedSyms++;
        }
      }
    }

    // 1. Workspace files & directories
    for (final entry in ctrl.dirEntries) {
      final fsPath = fileUriToPath(entry.uri);
      items.add(_MentionCandidate(
        category: entry.isDirectory ? 'Folder' : 'File',
        label: entry.name,
        subtitle: fsPath,
        insertText: '@$fsPath',
        icon: entry.isDirectory
            ? Icons.folder_outlined
            : Icons.description_outlined,
        filePath: fsPath,
        isDirectory: entry.isDirectory,
      ));
    }
    // 2. Active diffs (modified files)
    final seenPaths = <String>{
      for (final e in ctrl.dirEntries) fileUriToPath(e.uri).toLowerCase(),
    };
    for (final diff in ctrl.activeDiffs) {
      final fsPath = fileUriToPath(diff.uri);
      if (seenPaths.add(fsPath.toLowerCase())) {
        items.add(_MentionCandidate(
          category: 'Modified',
          label: diff.displayName,
          subtitle: fsPath,
          insertText: '@$fsPath',
          icon: Icons.edit_note_rounded,
          filePath: fsPath,
        ));
      }
    }
    // 3. Conversations
    for (final conv in ctrl.conversations.take(12)) {
      if (conv.cascadeId == ctrl.activeCascadeId) continue;
      items.add(_MentionCandidate(
        category: 'Chat',
        label: conv.title,
        subtitle: conv.workspaceName,
        insertText: '@[${conv.title}](conversation://${conv.cascadeId})',
        icon: Icons.chat_bubble_outline_rounded,
      ));
    }
    // 4. Rules & Skills
    for (final r in ctrl.rules) {
      items.add(_MentionCandidate(
        category: 'Rule',
        label: r.name,
        subtitle: r.description,
        insertText: '@${r.name}',
        icon: Icons.gavel_rounded,
      ));
    }
    for (final s in ctrl.skills) {
      items.add(_MentionCandidate(
        category: 'Skill',
        label: s.name,
        subtitle: s.description,
        insertText: '@${s.name}',
        icon: Icons.auto_awesome_outlined,
      ));
    }
    // 5. MCP Servers
    for (final srv in ctrl.mcpServers) {
      if (srv.disabled) continue;
      items.add(_MentionCandidate(
        category: 'MCP',
        label: srv.name,
        subtitle: '${srv.tools.length} tools',
        insertText: '@mcp:${srv.name}',
        icon: Icons.extension_outlined,
      ));
    }

    if (q.isEmpty) return items.take(12).toList();
    return items
        .where((it) =>
            it.label.toLowerCase().contains(q) ||
            it.subtitle.toLowerCase().contains(q) ||
            it.category.toLowerCase().contains(q))
        .take(12)
        .toList();
  }

  @override
  void dispose() {
    _dropChannel.setMethodCallHandler(null);
    widget.controller.mainConversationChanges.removeListener(_syncDraft);
    widget.controller.draftChanges.removeListener(_syncDraft);
    _inputCtrl.removeListener(_onInputChanged);
    _scrollCtrl.removeListener(_onScrollChanged);
    _inputCtrl.dispose();
    _chatSearchCtrl.dispose();
    _chatSearchFocusNode.dispose();
    _inputFocusNode.dispose();
    _scrollCtrl.dispose();
    _showScrollToBottom.dispose();
    _composerStatusScrollCtrl.dispose();
    _mentionScrollCtrl.dispose();
    _slashScrollCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final ctrl = widget.controller;
    if (!ctrl.serverStatus.isRunning ||
        ctrl.creatingConversation ||
        ctrl.activeCascadeId != _lastCascadeId ||
        isImeComposing(_inputCtrl.value)) {
      return;
    }
    final text = _inputCtrl.text.trim();
    final staged = List<PendingAttachment>.from(_attachments);
    if (text.isEmpty && staged.isEmpty) return;
    ctrl.clearDraft(_lastCascadeId);
    if (staged.isEmpty &&
        RegExp(r'^/btw(?:\s+.*)?$', caseSensitive: false, dotAll: true)
            .hasMatch(text)) {
      final question = text.replaceFirst(
        RegExp(r'^/btw(?:\s+)?', caseSensitive: false),
        '',
      );
      final target = ctrl.captureChatDraft();
      if (!await ctrl.askSideQuestion(question)) {
        ctrl.appendToChatDraft(text, target: target);
      }
      return;
    }
    final conversation = _lastCascadeId;
    final selectionRevision = _conversationSelectionRevision;
    final userScrollRevision = _userScrollRevision;
    await ctrl.sendMessage(text, attachments: staged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted &&
          ctrl.activeCascadeId == conversation &&
          _conversationSelectionRevision == selectionRevision &&
          _userScrollRevision == userScrollRevision) {
        _scrollToBottom();
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  Future<void> _pickFolderContext() async {
    final ctrl = widget.controller;
    final target = ctrl.captureChatDraft();
    final uri = await FilePicker.pickDirectory(dialogTitle: 'Add folder to context');
    if (uri != null) {
      final fsPath = fileUriToPath(uri.toString());
      ctrl.appendToChatDraft('@$fsPath ', target: target);
    }
  }

  void _insertInputPrefix(String snippet) {
    final cur = _inputCtrl.text;
    final next = cur.isEmpty || cur.endsWith(' ') || cur.endsWith('\n')
        ? '$cur$snippet'
        : '$cur $snippet';
    _inputCtrl.text = next;
    _inputCtrl.selection = TextSelection.collapsed(offset: next.length);
    _inputFocusNode.requestFocus();
  }

  Future<void> _pickAttachment() async {
    final ctrl = widget.controller;
    final target = ctrl.captureChatDraft();
    final files = await FilePicker.pickFiles(
      dialogTitle: 'Attach image or file',
    );
    final paths = files.map((file) => file.path).nonNulls.where((path) => path.isNotEmpty);
    await _attachFilePaths(paths.toList(), target: target, controller: ctrl);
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

  Map<String, SlashCommandItem> _allSlashCommands(AgyController ctrl) {
    final combined = <String, SlashCommandItem>{};

    void addIfAbsent(SlashCommandItem item) {
      final key = item.name.toLowerCase();
      if (key.length > 1) {
        combined.putIfAbsent(key, () => item);
      }
    }

    // 1. Server-reported slash commands
    for (final c in ctrl.slashCommands) {
      addIfAbsent(c);
    }
    // 2. Built-in Antigravity 2.0 slash commands (/btw, /goal, /plan, ...)
    for (final b in _builtinSlashCommands) {
      addIfAbsent(b);
    }
    // 3. MCP server prompts (/mcp:<server>:<prompt>)
    for (final srv in ctrl.mcpServers) {
      if (srv.disabled) continue;
      for (final prompt in srv.prompts) {
        addIfAbsent(
          SlashCommandItem(
            name: '/mcp:${srv.name}:${prompt.name}',
            title: 'mcp:${srv.name}:${prompt.name}',
            description: prompt.description,
            category: 'mcp',
          ),
        );
      }
    }
    // 4. Installed skills, plugin skills, and legacy workflows
    for (final s in ctrl.skills) {
      addIfAbsent(
        SlashCommandItem(
          name: '/${s.name}',
          title: s.name,
          description: s.description,
          category: 'skill',
        ),
      );
    }
    for (final plugin in ctrl.plugins) {
      if (!plugin.enabled || plugin.forceDisabled) continue;
      for (final skill in plugin.skills) {
        if (skill.disableSlashCommand || skill.name.trim().isEmpty) continue;
        addIfAbsent(
          SlashCommandItem(
            name: '/${skill.name}',
            title: skill.effectiveDisplayName,
            description: skill.description.isNotEmpty
                ? '${skill.description} (${plugin.effectiveDisplayName})'
                : 'From plugin ${plugin.effectiveDisplayName}',
            category: 'skill',
          ),
        );
      }
    }
    for (final w in ctrl.workflows) {
      addIfAbsent(
        SlashCommandItem(
          name: '/${w.name}',
          title: w.name,
          description: w.description,
          category: 'workflow',
        ),
      );
    }
    return combined;
  }

  IconData? _resolveInlineCommandIcon(String slashTokenLower) {
    final cmd = _allSlashCommands(widget.controller)[slashTokenLower];
    if (cmd == null) return null;
    return slashCommandIcon(cmd);
  }

  List<SlashCommandItem> _matchingSlashCommands(AgyController ctrl) {
    if (_slashQuery.isEmpty || _slashDismissed) return const [];
    final combined = _allSlashCommands(ctrl);

    final queryBody = _slashQuery.length > 1 ? _slashQuery.substring(1) : '';
    if (queryBody.isEmpty) {
      return combined.values.toList();
    }

    final starts = <SlashCommandItem>[];
    final contains = <SlashCommandItem>[];
    for (final item in combined.values) {
      final lower = item.displayName.toLowerCase();
      if (lower.startsWith(queryBody)) {
        starts.add(item);
      } else if (lower.contains(queryBody) ||
          item.description.toLowerCase().contains(queryBody)) {
        contains.add(item);
      }
    }
    return [...starts, ...contains];
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    return ListenableBuilder(
      listenable: Listenable.merge([
        ctrl.mainConversationChanges,
        ctrl.serverChanges,
        ctrl.settingsChanges,
        ctrl.workspaceChanges,
        ctrl.extensionsChanges,
        if (ctrl.activeCascadeId == null) ctrl.sidebarChanges,
      ]),
      builder: (context, _) => _buildPage(ctrl),
    );
  }

  Widget _buildPage(AgyController ctrl) {
    final steps = ctrl.activeVisibleSteps;
    if (steps.isEmpty) _clearTimelineCache();

    final isEmptyDraft =
        ctrl.activeCascadeId == null && steps.isEmpty && !ctrl.loadingConversation;

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyF, control: true): () {
          if (!isEmptyDraft) {
            if (!_chatSearchOpen) {
              _focusBeforeChatSearch = FocusManager.instance.primaryFocus;
              setState(() => _chatSearchOpen = true);
            }
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted && _chatSearchOpen) {
                _chatSearchFocusNode.requestFocus();
              }
            });
          }
        },
        if (_chatSearchOpen)
          const SingleActivator(LogicalKeyboardKey.escape): _closeChatSearch,
      },
      child: LayoutBuilder(
        builder: (context, constraints) => _buildChatBody(
          context,
          ctrl,
          steps,
          constraints,
          isEmptyDraft: isEmptyDraft,
        ),
      ),
    );
  }

  void _closeChatSearch() {
    final previousFocus = _focusBeforeChatSearch;
    _focusBeforeChatSearch = null;
    setState(() {
      _chatSearchOpen = false;
      _chatSearchQuery = '';
      _chatSearchCtrl.clear();
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted &&
          !_chatSearchOpen &&
          previousFocus != null &&
          previousFocus.context?.mounted == true &&
          previousFocus.canRequestFocus) {
        previousFocus.requestFocus();
      }
    });
  }

  Widget _buildChatBody(
    BuildContext context,
    AgyController ctrl,
    List<ChatStep> steps,
    BoxConstraints constraints, {
    required bool isEmptyDraft,
  }) {
    final horizontalInset = constraints.maxWidth < 480
        ? ExpressiveSpacing.medium
        : ExpressiveSpacing.extraLarge;
    final contentWidth = ctrl.settings.conversationMaxWidth;
    final showSearch = _chatSearchOpen && !isEmptyDraft;
    return Column(
      children: [
        _buildTopBar(context, ctrl, isEmptyDraft: isEmptyDraft),
        AgyAnimatedSize(
          duration: ExpressiveMotion.durationFast,
          curve: ExpressiveMotion.emphasizedDecelerate,
          alignment: Alignment.topCenter,
          child: showSearch
              ? Padding(
                  padding: EdgeInsets.fromLTRB(
                    horizontalInset,
                    4,
                    horizontalInset,
                    6,
                  ),
                  child: Center(
                    child: ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: contentWidth),
                      child: Row(
                        children: [
                          Expanded(
                            child: AgySearchField(
                              controller: _chatSearchCtrl,
                              focusNode: _chatSearchFocusNode,
                              hintText: 'Search in conversation…',
                              onChanged: (value) => setState(() {
                                _chatSearchQuery = value.trim().toLowerCase();
                              }),
                            ),
                          ),
                          const SizedBox(width: 4),
                          IconButton(
                            tooltip: 'Close search (Esc)',
                            onPressed: _closeChatSearch,
                            icon: const Icon(Icons.close_rounded, size: 16),
                          ),
                        ],
                      ),
                    ),
                  ),
                )
              : const SizedBox.shrink(),
        ),
        Expanded(
          child: isEmptyDraft
              ? _buildEmptyHero(context, ctrl)
              : _buildTimeline(
                  context,
                  ctrl,
                  steps,
                  horizontalInset,
                  math.min(
                    contentWidth,
                    constraints.maxWidth - 2 * horizontalInset,
                  ),
                ),
        ),
        Padding(
          padding: EdgeInsets.fromLTRB(horizontalInset, 4, horizontalInset, 16),
          child: Center(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: isEmptyDraft ? 780 : contentWidth,
                maxHeight: constraints.maxHeight * 0.72,
              ),
              child: _buildComposerArea(
                context,
                ctrl,
                isEmptyDraft: isEmptyDraft,
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildTopBar(
    BuildContext context,
    AgyController ctrl, {
    required bool isEmptyDraft,
  }) {
    if (isEmptyDraft) {
      if (!_page.sidebarCollapsed) {
        return const SizedBox(height: 8);
      }
      return Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 14, 4),
        child: Row(
          children: [
            IconButton(
              tooltip: 'Expand sidebar (Ctrl+B)',
              onPressed: () => _page.onToggleSidebar(),
              icon: const Icon(Icons.view_sidebar_outlined, size: 19),
            ),
          ],
        ),
      );
    }

    final cascadeId = ctrl.activeCascadeId;
    final active = ctrl.conversations
        .where((c) => c.cascadeId == cascadeId)
        .firstOrNull;
    final projectName = active?.workspaceName.isNotEmpty == true
        ? active!.workspaceName
        : (ctrl.draftProject?.name ?? '');
    final contextUsage = ctrl.settings.showContextWindow
        ? ctrl.activeContextUsage
        : null;
    const tools = {
      InspectorTab.overview: (Icons.dashboard_outlined, 'Overview'),
      InspectorTab.swarm: (Icons.hub_outlined, 'Swarm'),
      InspectorTab.files: (Icons.folder_copy_outlined, 'Files & Editor'),
      InspectorTab.diffs: (Icons.difference_outlined, 'Changes & Diffs'),
      InspectorTab.terminal: (Icons.terminal_rounded, 'Terminal'),
      InspectorTab.sidecars: (
        Icons.devices_other_rounded,
        'Device Hub & Compose Preview',
      ),
    };

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 4),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final showTools = !ctrl.isKnowledgeLayout;
          final labelScale = MediaQuery.textScalerOf(context).scale(14) / 14;
          final compact = constraints.maxWidth < 360 + 260 * labelScale;
          final showFullContext =
              constraints.maxWidth >= 450 + 380 * labelScale;
          return Row(
            children: [
              if (_page.sidebarCollapsed)
                IconButton(
                  tooltip: 'Expand sidebar (Ctrl+B)',
                  onPressed: () => _page.onToggleSidebar(),
                  icon: const Icon(Icons.view_sidebar_outlined, size: 19),
                ),
              Expanded(
                child: _ConversationHeading(
                  projectName: projectName,
                  active: active,
                  contextUsage: contextUsage,
                  showFullContext: showFullContext,
                ),
              ),
              if (showTools && !compact)
                for (final MapEntry(key: tab, value: (icon, label))
                    in tools.entries) ...[
                  const SizedBox(width: 4),
                  Badge(
                    isLabelVisible:
                        tab == InspectorTab.diffs &&
                        ctrl.activeDiffs.isNotEmpty,
                    label: Text('${ctrl.activeDiffs.length}'),
                    child: _topActionPill(
                      context,
                      icon: icon,
                      tooltip: label,
                      active: _page.inspectorOpen && _page.inspectorTab == tab,
                      onTap: () => _page.onOpenInspectorTab(tab),
                    ),
                  ),
                ],
              if (cascadeId != null || (showTools && compact))
                _ConversationActionsMenu(
                  showTools: showTools && compact,
                  hasConversation: cascadeId != null,
                  tools: tools,
                  activeTab: _page.inspectorOpen ? _page.inspectorTab : null,
                  onSelected: (action) async {
                    if (action is InspectorTab) {
                      _page.onOpenInspectorTab(action);
                    } else if (cascadeId != null) {
                      if (action == 'fork') {
                        await ctrl.forkConversation(cascadeId);
                      } else if (action == 'export') {
                        final md = await ctrl.exportConversationMarkdown(
                          cascadeId,
                        );
                        if (md != null && md.isNotEmpty) {
                          await Clipboard.setData(ClipboardData(text: md));
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text(
                                  'Conversation copied as Markdown',
                                ),
                                duration: Duration(seconds: 2),
                              ),
                            );
                          }
                        }
                      } else if (action == 'delete') {
                        await confirmConversationDeletion(
                          context,
                          ctrl,
                          cascadeId,
                          active?.title ??
                              'This conversation will be permanently deleted.',
                        );
                      }
                    }
                  },
                ),
            ],
          );
        },
      ),
    );
  }

  Widget _topActionPill(
    BuildContext context, {
    required IconData icon,
    required String tooltip,
    required bool active,
    required VoidCallback onTap,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return IconButton(
      tooltip: tooltip,
      onPressed: onTap,
      iconSize: 16,
      style: IconButton.styleFrom(
        backgroundColor: active
            ? scheme.secondaryContainer
            : Colors.transparent,
        foregroundColor: active
            ? scheme.onSecondaryContainer
            : scheme.onSurfaceVariant,
        shape: ExpressiveShape.border(ExpressiveShape.small),
      ),
      icon: Icon(icon),
    );
  }

  Widget _buildEmptyHero(BuildContext context, AgyController ctrl) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final userName = ctrl.authStatus.userName.trim();
    final firstName = userName.isEmpty
        ? ''
        : userName.split(RegExp(r'\s+')).first;
    final greeting = firstName.isNotEmpty
        ? 'Good to see you, $firstName. What\'s next?'
        : 'Good to see you. What\'s next?';

    return LayoutBuilder(
      builder: (context, constraints) {
        final titleScale = MediaQuery.textScalerOf(context).scale(24) / 24;
        final compact =
            constraints.maxWidth < 480 * titleScale ||
            constraints.maxHeight < 360 * titleScale;
        final emblemSize = compact ? 44.0 : 52.0;
        final starting = ctrl.serverStatus.isStarting;
        final running = ctrl.serverStatus.isRunning;
        final reduceMotion = MediaQuery.disableAnimationsOf(context);
        return Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 560),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox.square(
                    dimension: emblemSize,
                    child: AnimatedSwitcher(
                      duration: reduceMotion
                          ? Duration.zero
                          : ExpressiveMotion.durationFast,
                      switchInCurve: ExpressiveMotion.emphasizedDecelerate,
                      switchOutCurve: ExpressiveMotion.emphasizedAccelerate,
                      child: starting
                          ? Center(
                              key: const ValueKey('connecting'),
                              child: reduceMotion
                                  ? Icon(
                                      Icons.sync_rounded,
                                      size: 32,
                                      color: scheme.primary,
                                    )
                                  : ShapeLoadingIndicator(
                                      size: 32,
                                      color: scheme.primary,
                                    ),
                            )
                          : DecoratedBox(
                              key: const ValueKey('emblem'),
                              decoration: ShapeDecoration(
                                color: scheme.primaryContainer,
                                shape: ExpressiveIconShapeTheme.of(context)
                                    .border(emblemSize),
                              ),
                              child: Center(
                                child: CustomPaint(
                                  size: Size.square(emblemSize * 0.57),
                                  painter: _AntigravityEmblemPainter(
                                    topColor: scheme.onPrimaryContainer,
                                    bottomColor: scheme.onPrimaryContainer
                                        .withValues(alpha: 0.5),
                                  ),
                                ),
                              ),
                            ),
                    ),
                  ),
                  SizedBox(height: compact ? 12 : 16),
                  Text(
                    running
                        ? greeting
                        : (starting
                              ? 'Connecting to Antigravity…'
                              : 'Antigravity server is offline'),
                    textAlign: TextAlign.center,
                    style:
                        (compact
                                ? textTheme.titleLarge
                                : textTheme.headlineSmall)
                            ?.copyWith(
                              fontWeight: FontWeight.w500,
                              letterSpacing: -0.3,
                            ),
                  ),
                  if (!running && !starting) ...[
                    const SizedBox(height: 16),
                    FilledButton.tonalIcon(
                      onPressed: ctrl.startServer,
                      icon: const Icon(Icons.play_arrow_rounded),
                      label: const Text(
                        'Start language_server',
                        textAlign: TextAlign.center,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  List<ChatTimelineEntry> _buildTimelineEntries(List<ChatStep> steps) {
    // Match Antigravity 2.0 (1:1):
    // - Every `update_focus` starts a new collapsible work phase (`Worked for Xm >`
    //   when done, or `<focus>  1m 24s v` when active).
    // - `update_steps` renders only the latest live checklist card for each turn.
    // - Visible assistant plannerResponses, userInputs, notifyUser, and errors stay outside.
    final entries = <ChatTimelineEntry>[];
    var workBuf = <ChatStep>[];
    String? activeFocus;
    int? turnChecklistEntryIdx;

    void flushWork() {
      if (workBuf.isNotEmpty) {
        entries.add(ChatTimelineEntry.workGroup(
          List<ChatStep>.unmodifiable(workBuf),
          focusTitle: activeFocus,
        ));
        workBuf = <ChatStep>[];
      }
    }

    for (final step in steps) {
      if (step.kind == ChatStepKind.updateSteps) {
        flushWork();
        if (turnChecklistEntryIdx != null &&
            turnChecklistEntryIdx < entries.length) {
          entries[turnChecklistEntryIdx] = ChatTimelineEntry.single(step);
        } else {
          turnChecklistEntryIdx = entries.length;
          entries.add(ChatTimelineEntry.single(step));
        }
        continue;
      }

      if (step.kind == ChatStepKind.updateFocus) {
        flushWork();
        activeFocus = step.text.trim().isNotEmpty ? step.text.trim() : activeFocus;
        continue;
      }

      final hasVisibleAssistantReply =
          step.kind == ChatStepKind.plannerResponse &&
              (step.text.trim().isNotEmpty || step.mediaBase64.isNotEmpty);
      final staysOutside = step.waitingForInteraction ||
          step.kind == ChatStepKind.userInput ||
          step.kind == ChatStepKind.notifyUser ||
          step.kind == ChatStepKind.error ||
          step.mcpAppView != null ||
          hasVisibleAssistantReply;

      if (!staysOutside) {
        workBuf.add(step);
      } else {
        flushWork();
        if (step.kind == ChatStepKind.userInput) {
          activeFocus = null;
          turnChecklistEntryIdx = null;
        }
        entries.add(ChatTimelineEntry.single(step));
      }
    }
    flushWork();
    return entries;
  }

  List<String> _searchFieldsForStep(ChatStep step) =>
      _stepSearchFields[step] ??= [
        step.text.toLowerCase(),
        step.title.toLowerCase(),
      ];

  List<String> _searchFieldsFor(ChatTimelineEntry entry) =>
      _entrySearchFields[entry] ??= switch (entry.step) {
        final step? => _searchFieldsForStep(step),
        null => [
          if (entry.focusTitle case final title?) title.toLowerCase(),
          for (final step in entry.workGroup!) ..._searchFieldsForStep(step),
        ],
      };

  void _clearTimelineCache() {
    _cachedTimelineSteps = null;
    _cachedTimelineEntries = const [];
    _timelineIds = const {};
    _turnChangeSteps = null;
    _turnChangesByStep = const {};
    _expandedTurnChangeSteps.clear();
  }

  Widget _buildTimeline(
    BuildContext context,
    AgyController ctrl,
    List<ChatStep> steps,
    double horizontalInset,
    double contentWidth,
  ) {
    if (steps.isEmpty) {
      return _TimelineEmptyState(loading: ctrl.loadingConversation);
    }

    if (!identical(_cachedTimelineSteps, steps)) {
      _cachedTimelineSteps = steps;
      _cachedTimelineEntries = _buildTimelineEntries(steps);
      _timelineIds = ChatTimelineEntry.idsFor(_cachedTimelineEntries);
    }
    final allSteps = ctrl.activeSteps;
    if (!identical(_turnChangeSteps, allSteps)) {
      _turnChangeSteps = allSteps;
      _turnChangesByStep = _buildTurnChangeStats(allSteps);
    }
    final query = _chatSearchQuery;
    final entries = query.isEmpty
        ? _cachedTimelineEntries
        : _cachedTimelineEntries
              .where(
                (entry) =>
                    _searchFieldsFor(entry)
                        .any((field) => field.contains(query)),
              )
              .toList();

    final textScale = MediaQuery.textScalerOf(context).scale(14) / 14;
    bool isFinalTurnResponse(int entryIndex) =>
        entries[entryIndex].step?.kind == ChatStepKind.plannerResponse &&
        (entryIndex == entries.length - 1 ||
            entries[entryIndex + 1].step?.kind == ChatStepKind.userInput);
    return Stack(
      children: [
        ChatTimelineView(
          scopeId: (ctrl.activeCascadeId, _conversationSelectionRevision),
          scrollController: _scrollCtrl,
          padding: EdgeInsets.fromLTRB(horizontalInset, 14, horizontalInset, 16),
          maxContentWidth: ctrl.settings.conversationMaxWidth,
          entryIds: [for (final entry in entries.reversed) _timelineIds[entry]!],
          estimateExtent: (index) {
            final entryIndex = entries.length - 1 - index;
            return entries[entryIndex].estimateExtent(
              width: contentWidth,
              textScale: textScale,
              isActiveTurn: index == 0 && ctrl.activeIsRunning,
              showActionBar: isFinalTurnResponse(entryIndex),
            );
          },
          onUserScrollGesture: () => _userScrollRevision++,
          itemBuilder: (context, index) {
            final entryIndex = entries.length - 1 - index;
            final entry = entries[entryIndex];
            final isLatestEntry = index == 0;
            // Match Antigravity 2.0: show the assistant action bar (Copy, Thumbs,
            // Revert, Tokens) only on the final response of a turn (right before
            // the next user message or at the end of the conversation), not under
            // every short intermediate progress message.
            final showActionBar = isFinalTurnResponse(entryIndex);
            final turnChanges = showActionBar
                ? _turnChangesByStep[entry.step!.index]
                : null;
            return RepaintBoundary(
              child: Center(
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: ctrl.settings.conversationMaxWidth,
                  ),
                  child: SizedBox(
                    width: double.infinity,
                    child: entry.workGroup != null
                        ? WorkStepsGroupCard(
                            steps: entry.workGroup!,
                            showThinking: ctrl.settings.showThinking,
                            codeFontSize: ctrl.settings.codeFontSize,
                            isActiveTurn: isLatestEntry && ctrl.activeIsRunning,
                            focusTitle: entry.focusTitle,
                            onOpenFile: (uri) {
                              ctrl.openFile(uri);
                              if (!_page.inspectorOpen ||
                                  _page.inspectorTab != InspectorTab.files) {
                                _page.onOpenInspectorTab(InspectorTab.files);
                              }
                            },
                          )
                        : ChatStepCard(
                            step: entry.step!,
                            showThinking: ctrl.settings.showThinking,
                            codeFontSize: ctrl.settings.codeFontSize,
                            showActionBar: showActionBar,
                            controller: ctrl,
                            tokenUsage: showActionBar
                                ? ctrl.turnTokenUsageForStep(entry.step!.index)
                                : null,
                            turnFooter: turnChanges != null && turnChanges.files > 0
                                ? _buildTurnFilesChangedCard(
                                    stepIndex: entry.step!.index,
                                    turnChanges: turnChanges,
                                  )
                                : null,
                            onOpenFile: (uri) {
                              ctrl.openFile(uri);
                              if (!_page.inspectorOpen ||
                                  _page.inspectorTab != InspectorTab.files) {
                                _page.onOpenInspectorTab(InspectorTab.files);
                              }
                            },
                            onOpenCustomization: _page.onOpenCustomization,
                            onOpenSidecar: _page.onOpenSidecar,
                            onOpenConversation: _page.onOpenConversation,
                            onOpenMcpAppInSidePane: _page.onOpenMcpAppInSidePane,
                            cascadeId: ctrl.activeCascadeId,
                            onAddToChat: (quote) {
                              final quoted = quote
                                  .split('\n')
                                  .map((l) => '> $l')
                                  .join('\n');
                              _insertInputPrefix('$quoted\n\n');
                            },
                            onApproveInteraction: () =>
                                _handleInteraction(ctrl, entry.step!, allow: true),
                            onRejectInteraction: () =>
                                _handleInteraction(ctrl, entry.step!, allow: false),
                            onSubmitAskQuestion: (responses, {bool cancelled = false}) =>
                                ctrl.submitAskQuestion(
                              entry.step!.index,
                              responses,
                              cancelled: cancelled,
                            ),
                            onRevertHere: entry.step!.index >= 0 &&
                                    (entry.step!.kind == ChatStepKind.userInput ||
                                        entry.step!.kind == ChatStepKind.plannerResponse)
                                ? () => _confirmRevert(context, ctrl, entry.step!.index)
                                : null,
                            onEditMessage: entry.step!.index >= 0 &&
                                    entry.step!.kind == ChatStepKind.userInput
                                ? () => _editPastUserMessage(context, ctrl, entry.step!)
                                : null,
                            onFeedback: entry.step!.messageId.isNotEmpty
                                ? (pos) =>
                                    ctrl.sendFeedback(entry.step!.messageId, positive: pos)
                                : null,
                          ),
                  ),
                ),
              ),
            );
          },
        ),
        ValueListenableBuilder<bool>(
          valueListenable: _showScrollToBottom,
          child: _ScrollToLatestButton(onPressed: _scrollToBottom),
          builder: (context, show, child) =>
              show ? child! : const SizedBox.shrink(),
        ),
      ],
    );
  }

  Future<void> _editPastUserMessage(
    BuildContext context,
    AgyController ctrl,
    ChatStep step,
  ) async {
    final conversation = ctrl.activeCascadeId;
    var text = step.text;
    final updated = await showDialog<String>(
      context: context,
      animationStyle: MediaQuery.disableAnimationsOf(context)
          ? AnimationStyle.noAnimation
          : null,
      builder: (dCtx) => AlertDialog(
        title: const Text('Edit & Resend Message'),
        content: SizedBox(
          width: 460,
          child: TextFormField(
            initialValue: text,
            onChanged: (value) => text = value,
            autofocus: true,
            minLines: 2,
            maxLines: 8,
            decoration: agyFieldDecoration(
              dCtx,
              hintText: 'Edit your message…',
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dCtx).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dCtx).pop(text.trim()),
            child: const Text('Resend'),
          ),
        ],
      ),
    );
    if (!mounted || ctrl.activeCascadeId != conversation || updated == null ||
        (updated.isEmpty && step.mediaBase64.isEmpty)) {
      return;
    }
    final reverted = await ctrl.revertToStep(step.index, conversationOnly: true);
    if (reverted && mounted && ctrl.activeCascadeId == conversation) {
      await ctrl.sendMessage(updated, attachments: step.mediaBase64);
    }
  }

  Future<void> _editQueuedMessageDialog(
    BuildContext context,
    AgyController ctrl,
    QueuedChatMessage message,
  ) async {
    if (!ctrl.beginQueuedMessageEdit(message)) return;
    String? updated;
    var text = message.text;
    try {
      updated = await showDialog<String>(
        context: context,
        animationStyle: MediaQuery.disableAnimationsOf(context)
            ? AnimationStyle.noAnimation
            : null,
        builder: (dCtx) => AlertDialog(
          title: const Text('Edit Queued Message'),
          content: SizedBox(
            width: 420,
            child: TextFormField(
              initialValue: message.text,
              onChanged: (value) => text = value,
              autofocus: true,
              minLines: 2,
              maxLines: 6,
              decoration: agyFieldDecoration(
                dCtx,
                hintText: 'Edit queued message…',
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dCtx).pop(),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dCtx).pop(text.trim()),
              child: const Text('Save'),
            ),
          ],
        ),
      );
    } finally {
      ctrl.finishQueuedMessageEdit(message, updated);
    }
  }

  Future<void> _confirmRevert(
    BuildContext context,
    AgyController ctrl,
    int stepIndex,
  ) async {
    final conversation = ctrl.activeCascadeId;
    final confirmed = await showDialog<bool>(
      context: context,
      animationStyle: MediaQuery.disableAnimationsOf(context)
          ? AnimationStyle.noAnimation
          : null,
      builder: (ctx) => AlertDialog(
        title: const Text('Revert conversation?'),
        content: const Text(
          'This reverts the conversation back to this message.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Revert'),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted && ctrl.activeCascadeId == conversation) {
      await ctrl.revertToStep(stepIndex);
    }
  }

  void _handleInteraction(AgyController ctrl, ChatStep step, {required bool allow}) {
    ctrl.respondToInteraction(
      stepIndex: step.index,
      interactionPayload: chatInteractionDecision(step.kind, allow),
    );
  }

  Map<int, _TurnChanges> _buildTurnChangeStats(List<ChatStep> steps) {
    final stats = <int, _TurnChanges>{};
    final byKey = <String, _TurnFileChange>{};
    var added = 0;
    var removed = 0;
    _TurnChanges? turnChanges;
    for (final step in steps) {
      if (step.kind == ChatStepKind.userInput) {
        byKey.clear();
        added = 0;
        removed = 0;
        turnChanges = null;
      } else if (step.kind == ChatStepKind.plannerResponse &&
          byKey.isNotEmpty) {
        // Search can make an intermediate response the last visible one in a turn.
        stats[step.index] = turnChanges ??= (
          files: byKey.length,
          added: added,
          removed: removed,
          entries: byKey.values.toList(growable: false),
        );
      } else if (step.kind == ChatStepKind.codeAction && !step.isArtifact) {
        final uri = step.fileUri ?? '';
        final key = (uri.isNotEmpty ? uri : step.text).toLowerCase();
        if (key.isEmpty) continue;

        final match = _changeStatPattern.firstMatch(step.subtitle);
        final stepAdded = int.tryParse(match?.group(1) ?? '') ?? 0;
        final stepRemoved = int.tryParse(match?.group(2) ?? '') ?? 0;
        added += stepAdded;
        removed += stepRemoved;
        turnChanges = null;

        final previous = byKey[key];
        if (previous != null) {
          byKey[key] = (
            uri: previous.uri,
            fileName: previous.fileName,
            dirPath: previous.dirPath,
            added: previous.added + stepAdded,
            removed: previous.removed + stepRemoved,
          );
        } else {
          final path = (uri.isNotEmpty ? fileUriToPath(uri) : step.text)
              .replaceAll(r'\', '/');
          final parts = path
              .split('/')
              .where((part) => part.isNotEmpty)
              .toList();
          byKey[key] = (
            uri: uri,
            fileName: parts.isEmpty ? step.text : parts.last,
            dirPath: parts.take(parts.isEmpty ? 0 : parts.length - 1).join('/'),
            added: stepAdded,
            removed: stepRemoved,
          );
        }
      }
    }
    return stats;
  }

  Widget _buildTurnFilesChangedCard({
    required int stepIndex,
    required _TurnChanges turnChanges,
  }) {
    final expanded = _expandedTurnChangeSteps.contains(stepIndex);
    return _TurnFilesChangedCard(
      turnChanges: turnChanges,
      expanded: expanded,
      onToggle: () => setState(() {
        if (expanded) {
          _expandedTurnChangeSteps.remove(stepIndex);
        } else {
          _expandedTurnChangeSteps.add(stepIndex);
        }
      }),
      onReview: () => _page.onOpenInspectorTab(InspectorTab.diffs),
      onOpenFile: (uri) {
        final openReviewFile = _page.onOpenReviewFile;
        if (uri.isNotEmpty && openReviewFile != null) {
          openReviewFile(uri);
        } else {
          _page.onOpenInspectorTab(InspectorTab.diffs);
        }
      },
    );
  }

  Widget _buildQueuedMessage(
    BuildContext context,
    AgyController ctrl,
    QueuedChatMessage message,
  ) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final error = message.error;
    final titleColor = error == null
        ? scheme.onSurface
        : scheme.onErrorContainer;
    final detailColor = error == null
        ? scheme.onSurfaceVariant
        : scheme.onErrorContainer;
    final status = error != null
        ? 'Send failed'
        : message.sending
        ? 'Sending…'
        : 'Queued';
    final label = [
      if (message.text.isNotEmpty) message.text,
      if (message.attachments.isNotEmpty)
        '${message.attachments.length} attachment(s)',
    ].join(' · ');
    return Padding(
      key: ObjectKey(message),
      padding: const EdgeInsets.only(bottom: 4),
      child: Material(
        color: error == null ? scheme.surfaceContainer : scheme.errorContainer,
        borderRadius: ExpressiveShape.radius(ExpressiveShape.small),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(10, 4, 4, 4),
          child: LayoutBuilder(
            builder: (context, constraints) => Row(
              children: [
                Icon(
                  error != null
                      ? Icons.error_outline
                      : Icons.schedule_send_rounded,
                  size: 14,
                  color: error != null
                      ? scheme.onErrorContainer
                      : scheme.primary,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Tooltip(
                    message: error ?? status,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          status,
                          style: theme.textTheme.labelMedium?.copyWith(
                            color: titleColor,
                          ),
                        ),
                        if (label.isNotEmpty)
                          Text(
                            label,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: detailColor,
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                if (error != null || !message.sending)
                  ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: constraints.maxWidth * 0.6,
                    ),
                    child: Wrap(
                      alignment: WrapAlignment.end,
                      children: [
                        if (error != null)
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            color: detailColor,
                            tooltip: 'Retry sending',
                            icon: const Icon(Icons.refresh_rounded, size: 16),
                            onPressed: () => ctrl.retryQueuedMessage(message),
                          ),
                        if (!message.sending) ...[
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            color: detailColor,
                            tooltip: 'Edit queued message',
                            icon: const Icon(Icons.edit_outlined, size: 16),
                            onPressed: () => _editQueuedMessageDialog(
                              context,
                              ctrl,
                              message,
                            ),
                          ),
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            color: detailColor,
                            tooltip: 'Cancel queued message',
                            icon: const Icon(Icons.close_rounded, size: 16),
                            onPressed: () => ctrl.dismissQueuedMessage(message),
                          ),
                        ],
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildComposerArea(
    BuildContext context,
    AgyController ctrl, {
    required bool isEmptyDraft,
  }) {
    final slashMatches = _matchingSlashCommands(ctrl);
    final mentionMatches = _matchingMentions(ctrl);
    final hasSuggestions = slashMatches.isNotEmpty || mentionMatches.isNotEmpty;
    final hasStatus = (!isEmptyDraft && ctrl.showOpenElsewhereBanner) ||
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
    required List<_MentionCandidate> mentionMatches,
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
                      Icons.warning_amber_rounded,
                      size: 16,
                      color: scheme.tertiary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'This conversation is open in another app. Sending messages here may cause conflicts.',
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
                          'Reload',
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
                          Icons.close_rounded,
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
        _McpSignInPrompts(controller: ctrl),
        for (final message in ctrl.queuedMessages)
          _buildQueuedMessage(context, ctrl, message),
        if (ctrl.activeIsRunning)
          Padding(
            padding: const EdgeInsets.only(left: 14, bottom: 8),
            child: Row(
              children: [
                SizedBox(
                  width: 13,
                  height: 13,
                  child: MediaQuery.disableAnimationsOf(context)
                      ? Icon(Icons.sync_rounded, size: 13, color: scheme.primary)
                      : CircularProgressIndicator(
                          strokeWidth: 2,
                          color: scheme.primary,
                        ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    ctrl.activeExecutionStatus.isNotEmpty
                        ? ctrl.activeExecutionStatus
                        : (!ctrl.activeGenerating &&
                              ctrl.activeBackgroundTaskCount > 0)
                        ? '${ctrl.activeBackgroundTaskCount} ${ctrl.activeBackgroundTaskCount == 1 ? 'task' : 'tasks'} running'
                        : (!ctrl.activeGenerating &&
                              ctrl.activeHasRunningSubagents)
                        ? 'Subagent running…'
                        : 'Working…',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.labelMedium
                        ?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                ),
              ],
            ),
          ),
        if (mentionMatches.isNotEmpty)
          _MentionSuggestions(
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
          _SlashSuggestions(
            key: ValueKey((_slashQuery, _slashStartOffset)),
            items: slashMatches,
            selectedIndex: _slashSelectedIndex,
            maxHeight: maxSuggestionsHeight,
            scrollController: _slashScrollCtrl,
            onSelected: _applySlashCommand,
            onHoverIndex: (index) {
              if (_slashSelectedIndex != index) {
                setState(() => _slashSelectedIndex = index);
              }
            },
          ),
      ],
    );
  }

  Widget _buildComposerCard(
    BuildContext context,
    AgyController ctrl, {
    required bool isEmptyDraft,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final selectedModel = ctrl.selectedModelOption;

    return ListenableBuilder(
      listenable: _inputFocusNode,
      builder: (context, child) => Material(
        color: scheme.surfaceContainerLow,
        animationDuration: MediaQuery.disableAnimationsOf(context)
            ? Duration.zero
            : ExpressiveMotion.durationFast,
        shape: RoundedRectangleBorder(
          borderRadius: const BorderRadius.all(Radius.circular(10)),
          side: BorderSide(
            color: _inputFocusNode.hasFocus
                ? scheme.primary
                : scheme.outlineVariant.withValues(alpha: 0.6),
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: child,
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
              _ComposerAttachments(
                attachments: _attachments,
                onRemove: _removeAttachment,
                onPreview: _openAttachmentImagePreview,
              ),
              const SizedBox(height: 10),
            ],
            _ComposerInput(
              controller: _inputCtrl,
              focusNode: _inputFocusNode,
              enabled: ctrl.serverStatus.isRunning,
            ),
            const SizedBox(height: 8),
            LayoutBuilder(
              builder: (context, constraints) {
                final labelWidth =
                    MediaQuery.textScalerOf(context).scale(12) / 12;
                final compact = constraints.maxWidth < 460 + 90 * labelWidth;
                final isFast = ctrl.plannerMode == 'fast';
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
                            onPickFolder: _pickFolderContext,
                            onInsertMention: () => _insertInputPrefix('@'),
                            onInsertAction: () => _insertInputPrefix('/'),
                            onInsertBrowser: () =>
                                _insertInputPrefix('/browser '),
                            onSetupDrive: () => _page.onOpenPlugins?.call(),
                          ),
                          ModelPickerButton(
                            compact: compact,
                            models: ctrl.models,
                            selected: selectedModel,
                            quotaGroups: ctrl.quotaGroups,
                            planName: ctrl.authStatus.planName,
                            refreshingQuota: ctrl.refreshingQuota,
                            emptyLabel:
                                (ctrl.serverStatus.isRunning &&
                                    ctrl.authChecked &&
                                    !ctrl.authStatus.hasValidAuth &&
                                    !ctrl.loginInProgress)
                                ? 'Sign in to load models'
                                : 'Loading models…',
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
                          Tooltip(
                            message: isFast
                                ? 'Fast mode (click to switch to Planning)'
                                : 'Planning mode (click to switch to Fast)',
                            child: InkWell(
                              borderRadius: ExpressiveShape.radius(
                                ExpressiveShape.small,
                              ),
                              onTap: () => ctrl.setPlannerMode(
                                isFast ? 'planning' : 'fast',
                              ),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 5,
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      isFast
                                          ? Icons.bolt_rounded
                                          : Icons.architecture_rounded,
                                      size: 16,
                                      color: isFast
                                          ? scheme.primary
                                          : scheme.onSurfaceVariant,
                                    ),
                                    if (!compact) ...[
                                      const SizedBox(width: 4),
                                      Text(
                                        isFast ? 'Fast' : 'Planning',
                                        style: Theme.of(context)
                                            .textTheme
                                            .labelMedium
                                            ?.copyWith(
                                              color: scheme.onSurfaceVariant,
                                              fontWeight: FontWeight.w500,
                                            ),
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                            ),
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
                    _ComposerSendButton(
                      generating: ctrl.activeGenerating,
                      hasContent: _hasInput || _attachments.isNotEmpty,
                      sendImmediately:
                          ctrl.settings.queuedMessageDelivery == 'immediate',
                      useCtrlEnter: ctrl.settings.sendKeyMode == 'ctrl_enter',
                      onCancel: ctrl.cancelActiveCascade,
                      onSubmit:
                          ctrl.serverStatus.isRunning &&
                              !ctrl.creatingConversation
                          ? () => _submit()
                          : null,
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
    final scheme = Theme.of(context).colorScheme;
    final draftProj = ctrl.draftProject;
    final branch = ctrl.vcsState.currentRef;

    return Wrap(
      spacing: 4,
      runSpacing: 4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        EnvironmentPickerButton(
          isCloud: ctrl.isCloudMode,
          cloudAvailable: ctrl.cloudAvailable,
          cloudUnavailableReason: ctrl.cloudUnavailableReason,
          onSelected: ctrl.setExecutionMode,
        ),
        ProjectPickerButton(
          projects: ctrl.visibleProjects,
          selected: draftProj,
          onSelected: ctrl.setDraftProject,
          onCreateNewProject: _createProjectFromPicker,
        ),
        if (draftProj != null && branch.isNotEmpty) ...[
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.account_tree_outlined,
                size: 13.5,
                color: scheme.onSurfaceVariant,
              ),
              const SizedBox(width: 4),
              Flexible(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 144),
                  child: Tooltip(
                    message: branch,
                    child: Text(
                      branch,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.labelSmall
                          ?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ],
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
    final bytes = decodeBase64Cached(att.base64Data);
    if (bytes == null || !context.mounted) return;
    await showDialog<void>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: 0.82),
      animationStyle: MediaQuery.disableAnimationsOf(context)
          ? AnimationStyle.noAnimation
          : null,
      builder: (dialogCtx) {
        final scheme = Theme.of(dialogCtx).colorScheme;
        return Dialog(
          backgroundColor: scheme.surfaceContainerLow,
          insetPadding: const EdgeInsets.all(24),
          clipBehavior: Clip.antiAlias,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 1080, maxHeight: 780),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 10, 8),
                  child: Row(
                    children: [
                      Icon(
                        Icons.image_outlined,
                        size: 16,
                        color: scheme.primary,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          att.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(dialogCtx).textTheme.labelLarge
                              ?.copyWith(fontWeight: FontWeight.w600),
                        ),
                      ),
                      IconButton(
                        tooltip: 'Close',
                        visualDensity: VisualDensity.compact,
                        onPressed: () => Navigator.of(dialogCtx).pop(),
                        icon: const Icon(Icons.close_rounded, size: 18),
                      ),
                    ],
                  ),
                ),
                Flexible(
                  child: Container(
                    color: scheme.surfaceContainerLowest,
                    padding: const EdgeInsets.all(12),
                    child: InteractiveViewer(
                      minScale: 0.5,
                      maxScale: 6.0,
                      child: Center(
                        child: Image.memory(
                          bytes,
                          fit: BoxFit.contain,
                          cacheWidth: boundedImageCachePxForDpr(
                            1920,
                            MediaQuery.devicePixelRatioOf(dialogCtx),
                            maxPx: 2560,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// Minimal Antigravity arch emblem painted smoothly for the empty chat hero.
class _AntigravityEmblemPainter extends CustomPainter {
  const _AntigravityEmblemPainter({
    required this.topColor,
    required this.bottomColor,
  });

  final Color topColor;
  final Color bottomColor;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final path = Path()
      ..moveTo(w * 0.14, h * 0.88)
      ..cubicTo(w * 0.25, h * 0.56, w * 0.34, h * 0.12, w * 0.50, h * 0.12)
      ..cubicTo(w * 0.66, h * 0.12, w * 0.75, h * 0.56, w * 0.86, h * 0.88)
      ..cubicTo(w * 0.73, h * 0.78, w * 0.63, h * 0.54, w * 0.50, h * 0.54)
      ..cubicTo(w * 0.37, h * 0.54, w * 0.27, h * 0.78, w * 0.14, h * 0.88)
      ..close();

    final paint = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [topColor, bottomColor],
      ).createShader(Rect.fromLTWH(0, 0, w, h))
      ..style = PaintingStyle.fill;

    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant _AntigravityEmblemPainter oldDelegate) =>
      topColor != oldDelegate.topColor || bottomColor != oldDelegate.bottomColor;
}

class _MentionCandidate {
  const _MentionCandidate({
    required this.category,
    required this.label,
    required this.subtitle,
    required this.insertText,
    required this.icon,
    this.filePath,
    this.isDirectory = false,
  });

  final String category;
  final String label;
  final String subtitle;
  final String insertText;
  final IconData icon;
  final String? filePath;
  final bool isDirectory;
}

const int kMaxAttachmentBytes = 15 * 1024 * 1024;

String _guessAttachmentMime(String path) {
  final ext = p.extension(path).toLowerCase();
  return switch (ext) {
    '.png' => 'image/png',
    '.jpg' || '.jpeg' => 'image/jpeg',
    '.webp' => 'image/webp',
    '.gif' => 'image/gif',
    '.pdf' => 'application/pdf',
    '.json' => 'application/json',
    '.md' => 'text/markdown',
    _ => 'text/plain',
  };
}

@visibleForTesting
Future<List<PendingAttachment>> readPendingAttachmentsFromPaths(
  List<String> paths, {
  File Function(String path)? fileFactory,
  int maxBytes = kMaxAttachmentBytes,
}) async {
  final openFile = fileFactory ?? File.new;
  final added = <PendingAttachment>[];
  for (final path in paths) {
    try {
      final f = openFile(path);
      if (!await f.exists()) continue;
      if (await f.length() > maxBytes) continue;
      final bytes = await f.readAsBytes();
      if (bytes.length > maxBytes) continue;
      added.add(PendingAttachment(
        name: p.basename(path),
        mimeType: _guessAttachmentMime(path),
        base64Data: base64Encode(bytes),
        filePath: path,
      ));
    } catch (e) {
      reportCaughtError('ATTACH_FILE', e);
    }
  }
  return added;
}

class _ConversationHeading extends StatelessWidget {
  const _ConversationHeading({
    required this.projectName,
    required this.active,
    required this.contextUsage,
    required this.showFullContext,
  });

  final String projectName;
  final ConversationSummary? active;
  final ContextUsage? contextUsage;
  final bool showFullContext;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final active = this.active;
    final contextUsage = this.contextUsage;
    return Row(
      children: [
        if (projectName.isNotEmpty)
          Flexible(
            child: Tooltip(
              message: projectName,
              child: Text(
                projectName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: textTheme.bodyMedium?.copyWith(
                  color: scheme.onSurfaceVariant,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
          ),
        if (projectName.isNotEmpty && active != null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6),
            child: Text(
              '/',
              style: textTheme.bodyMedium?.copyWith(
                color: scheme.onSurfaceVariant.withValues(alpha: 0.5),
              ),
            ),
          ),
        if (active != null)
          Flexible(
            flex: 2,
            child: Tooltip(
              message: active.title,
              child: Text(
                active.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: textTheme.bodyMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
        if (active?.isCloud == true) ...[
          const SizedBox(width: 6),
          Tooltip(
            message: 'Cloud conversation',
            child: Icon(
              Icons.cloud_outlined,
              size: 15,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
        if (contextUsage != null && contextUsage.maxContextTokens > 0) ...[
          const SizedBox(width: 6),
          Tooltip(
            message:
                'Context window: ${formatTokenCount(contextUsage.estimatedTokensUsed)} used / '
                '${formatTokenCount(contextUsage.maxContextTokens)} max '
                '(${formatTokenCount(contextUsage.remainingTokens)} left)',
            child: Material(
              color: scheme.surfaceContainerLow,
              borderRadius: BorderRadius.circular(999),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox.square(
                      dimension: 12,
                      child: CircularProgressIndicator(
                        value: contextUsage.fraction,
                        strokeWidth: 2,
                        backgroundColor: scheme.surfaceContainerHighest,
                        color: contextUsage.fraction > 0.85
                            ? scheme.error
                            : scheme.primary,
                      ),
                    ),
                    if (showFullContext) ...[
                      const SizedBox(width: 6),
                      Text(
                        '${(contextUsage.fraction * 100).round()}% · '
                        '${formatTokenCount(contextUsage.estimatedTokensUsed)} / '
                        '${formatTokenCount(contextUsage.maxContextTokens)} · '
                        '${formatTokenCount(contextUsage.remainingTokens)} left',
                        style: textTheme.labelSmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }
}

class _TimelineEmptyState extends StatelessWidget {
  const _TimelineEmptyState({required this.loading});

  final bool loading;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (loading) ...[
              if (MediaQuery.disableAnimationsOf(context))
                Icon(Icons.sync_rounded, size: 24, color: scheme.primary)
              else
                ShapeLoadingIndicator(size: 24, color: scheme.primary),
              const SizedBox(height: 12),
            ],
            Text(
              loading
                  ? 'Loading conversation…'
                  : 'Send a message to start this conversation.',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ScrollToLatestButton extends StatelessWidget {
  const _ScrollToLatestButton({required this.onPressed});

  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return Positioned(
      right: 28,
      bottom: 14,
      child: Tooltip(
        message: 'Scroll to latest message',
        child: FilledButton.tonal(
          onPressed: onPressed,
          style: FilledButton.styleFrom(
            shape: const CircleBorder(),
            padding: EdgeInsets.zero,
            minimumSize: const Size(36, 36),
            maximumSize: const Size(36, 36),
          ),
          child: const Icon(Icons.arrow_downward_rounded, size: 18),
        ),
      ),
    );
  }
}

typedef _TurnFileChange = ({
  String uri,
  String fileName,
  String dirPath,
  int added,
  int removed,
});

typedef _TurnChanges = ({
  int files,
  int added,
  int removed,
  List<_TurnFileChange> entries,
});

class _TurnFilesChangedCard extends StatelessWidget {
  const _TurnFilesChangedCard({
    required this.turnChanges,
    required this.expanded,
    required this.onToggle,
    required this.onReview,
    required this.onOpenFile,
  });

  final _TurnChanges turnChanges;
  final bool expanded;
  final VoidCallback onToggle;
  final VoidCallback onReview;
  final ValueChanged<String> onOpenFile;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final duration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : ExpressiveMotion.durationFast;
    return Material(
      color: scheme.surfaceContainerLow,
      borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: InkWell(
                  onTap: onToggle,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
                    child: Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          '${turnChanges.files} ${turnChanges.files == 1 ? 'file' : 'files'} changed',
                          style: Theme.of(context).textTheme.labelMedium
                              ?.copyWith(
                                color: scheme.onSurface,
                                fontWeight: FontWeight.w500,
                              ),
                        ),
                        if (turnChanges.added > 0 ||
                            turnChanges.removed > 0) ...[
                          Text(
                            '+${turnChanges.added}',
                            style: Theme.of(context).textTheme.labelMedium
                                ?.copyWith(
                                  fontFamily: kCodeFontFamily,
                                  fontWeight: FontWeight.w600,
                                  color: diffAddedForeground(scheme.brightness),
                                  fontFeatures: const [
                                    FontFeature.tabularFigures(),
                                  ],
                                ),
                          ),
                          Text(
                            '-${turnChanges.removed}',
                            style: Theme.of(context).textTheme.labelMedium
                                ?.copyWith(
                                  fontFamily: kCodeFontFamily,
                                  fontWeight: FontWeight.w600,
                                  color: diffRemovedForeground(
                                    scheme.brightness,
                                  ),
                                  fontFeatures: const [
                                    FontFeature.tabularFigures(),
                                  ],
                                ),
                          ),
                        ],
                        AnimatedRotation(
                          turns: expanded ? 0.25 : 0.0,
                          duration: duration,
                          curve: ExpressiveMotion.emphasizedDecelerate,
                          child: Icon(
                            Icons.keyboard_arrow_right_rounded,
                            size: 16,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: Material(
                  color: scheme.surfaceContainerHigh,
                  borderRadius: ExpressiveShape.radius(ExpressiveShape.small),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: onReview,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 5,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.difference_outlined,
                            size: 13,
                            color: scheme.onSurfaceVariant,
                          ),
                          const SizedBox(width: 5),
                          Text(
                            'Review',
                            style: Theme.of(context).textTheme.labelSmall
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
            ],
          ),
          AgyAnimatedSize(
            duration: ExpressiveMotion.durationFast,
            curve: ExpressiveMotion.emphasizedDecelerate,
            alignment: Alignment.topCenter,
            child: (expanded && turnChanges.entries.isNotEmpty)
                ? Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Divider(
                        height: 1,
                        color: scheme.outlineVariant.withValues(alpha: 0.25),
                      ),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxHeight: 220),
                        child: ListView.builder(
                          shrinkWrap: true,
                          padding: const EdgeInsets.symmetric(vertical: 4),
                          itemCount: turnChanges.entries.length,
                          itemBuilder: (context, idx) {
                            final entry = turnChanges.entries[idx];
                            return _TurnChangedFileRow(
                              entry: entry,
                              onTap: () => onOpenFile(entry.uri),
                            );
                          },
                        ),
                      ),
                    ],
                  )
                : const SizedBox.shrink(),
          ),
        ],
      ),
    );
  }
}

class _TurnChangedFileRow extends StatelessWidget {
  const _TurnChangedFileRow({required this.entry, required this.onTap});

  final _TurnFileChange entry;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
        child: Row(
          children: [
            AgyFileIcon(entry.fileName, size: 14),
            const SizedBox(width: 8),
            Expanded(
              child: Tooltip(
                message: entry.dirPath.isEmpty
                    ? entry.fileName
                    : '${entry.dirPath}/${entry.fileName}',
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      entry.fileName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.labelMedium?.copyWith(
                        color: scheme.onSurface,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    if (entry.dirPath.isNotEmpty)
                      Text(
                        entry.dirPath,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.labelSmall
                            ?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                  ],
                ),
              ),
            ),
            if (entry.added > 0 || entry.removed > 0) ...[
              const SizedBox(width: 8),
              Text(
                '+${entry.added}',
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  fontFamily: kCodeFontFamily,
                  fontWeight: FontWeight.w600,
                  color: diffAddedForeground(scheme.brightness),
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
              const SizedBox(width: 5),
              Text(
                '-${entry.removed}',
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  fontFamily: kCodeFontFamily,
                  fontWeight: FontWeight.w600,
                  color: diffRemovedForeground(scheme.brightness),
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _McpSignInPrompts extends StatelessWidget {
  const _McpSignInPrompts({required this.controller});

  final AgyController controller;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller.extensionsChanges,
      builder: (context, _) {
        final servers = controller.mcpServersNeedingAuth;
        if (servers.isEmpty) return const SizedBox.shrink();
        final scheme = Theme.of(context).colorScheme;
        return Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final srv in servers)
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Material(
                    color: scheme.surfaceContainerHigh,
                    shape: RoundedRectangleBorder(
                      borderRadius: ExpressiveShape.radius(
                        ExpressiveShape.medium,
                      ),
                      side: BorderSide(
                        color: scheme.primary.withValues(alpha: 0.35),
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
                            Icons.vpn_key_outlined,
                            size: 16,
                            color: scheme.primary,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              '${srv.name} requires sign-in to connect.',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.bodySmall
                                  ?.copyWith(color: scheme.onSurface),
                            ),
                          ),
                          const SizedBox(width: 8),
                          FilledButton.tonal(
                            onPressed: () =>
                                controller.startMcpOAuthSignIn(srv),
                            style: FilledButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 4,
                              ),
                            ),
                            child: const Text('Sign in'),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

const _suggestionListPadding = 4.0;

double _suggestionRowHeight(BuildContext context) {
  final textTheme = Theme.of(context).textTheme;
  final scaler = MediaQuery.textScalerOf(context);
  final body = textTheme.bodySmall;
  final label = textTheme.labelSmall;
  final bodyHeight = scaler.scale(body?.fontSize ?? 12) * (body?.height ?? 1.4);
  final labelHeight =
      scaler.scale(label?.fontSize ?? 11) * (label?.height ?? 1.4);
  return math.max(16, math.max(bodyHeight, labelHeight)).ceilToDouble() + 14;
}

class _ComposerSuggestionRow extends StatelessWidget {
  const _ComposerSuggestionRow({
    required this.selected,
    required this.icon,
    required this.onTap,
    required this.onHover,
    required this.title,
    required this.subtitle,
    this.category,
    this.leadingOverride,
  });

  final bool selected;
  final IconData icon;
  final VoidCallback onTap;
  final VoidCallback onHover;
  final String title;
  final String subtitle;
  final String? category;
  final Widget? leadingOverride;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final textTheme = Theme.of(context).textTheme;
    final primaryColor = selected
        ? scheme.onSecondaryContainer
        : scheme.onSurface;
    final secondaryColor = selected
        ? scheme.onSecondaryContainer
        : scheme.onSurfaceVariant;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
      child: ClipRRect(
        borderRadius: ExpressiveShape.radius(ExpressiveShape.small),
        child: Container(
          color: selected ? scheme.secondaryContainer : Colors.transparent,
          child: Material(
            type: MaterialType.transparency,
            child: MouseRegion(
              onHover: (_) => onHover(),
              child: InkWell(
                onTap: onTap,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                  child: Row(
                    children: [
                      AnimatedScale(
                        scale: selected ? 1.12 : 1,
                        duration: reduceMotion
                            ? Duration.zero
                            : ExpressiveMotion.durationFast,
                        curve: ExpressiveMotion.emphasizedDecelerate,
                        child:
                            leadingOverride ??
                            Icon(icon, size: 16, color: secondaryColor),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: LayoutBuilder(
                          builder: (context, constraints) {
                            final scale =
                                MediaQuery.textScalerOf(context).scale(12) / 12;
                            final showCategory =
                                category != null &&
                                constraints.maxWidth >= 148 * scale;
                            final categoryWidth = math.min(
                              80.0,
                              constraints.maxWidth * 0.32,
                            );
                            final labelWidth =
                                constraints.maxWidth -
                                (showCategory ? categoryWidth + 8 : 0);
                            final showSubtitle =
                                subtitle.isNotEmpty &&
                                labelWidth >= 140 * scale;
                            final detailStyle = textTheme.labelSmall?.copyWith(
                              color: secondaryColor,
                            );

                            return Row(
                              children: [
                                ConstrainedBox(
                                  constraints: BoxConstraints(
                                    maxWidth: showSubtitle
                                        ? labelWidth - 48 * scale
                                        : labelWidth,
                                  ),
                                  child: Text(
                                    title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: textTheme.bodySmall?.copyWith(
                                      fontWeight: FontWeight.w600,
                                      color: primaryColor,
                                    ),
                                  ),
                                ),
                                if (showSubtitle) ...[
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      subtitle,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: detailStyle,
                                    ),
                                  ),
                                ] else if (showCategory)
                                  const Spacer(),
                                if (showCategory) ...[
                                  const SizedBox(width: 8),
                                  ConstrainedBox(
                                    constraints: BoxConstraints(
                                      maxWidth: categoryWidth,
                                    ),
                                    child: Text(
                                      category!,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: detailStyle,
                                    ),
                                  ),
                                ],
                              ],
                            );
                          },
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
    );
  }
}

class _MentionSuggestions extends StatelessWidget {
  const _MentionSuggestions({
    super.key,
    required this.items,
    required this.selectedIndex,
    required this.maxHeight,
    required this.scrollController,
    required this.onSelected,
    required this.onHoverIndex,
  });

  final List<_MentionCandidate> items;
  final int selectedIndex;
  final double maxHeight;
  final ScrollController scrollController;
  final ValueChanged<_MentionCandidate> onSelected;
  final ValueChanged<int> onHoverIndex;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: scheme.surfaceContainerHigh,
        elevation: 4,
        shadowColor: Colors.black.withValues(alpha: 0.32),
        borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
        clipBehavior: Clip.antiAlias,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxHeight),
          child: ListView.builder(
            controller: scrollController,
            primary: false,
            shrinkWrap: true,
            itemExtent: _suggestionRowHeight(context),
            padding: const EdgeInsets.symmetric(
              vertical: _suggestionListPadding,
            ),
            itemCount: items.length,
            itemBuilder: (context, index) {
              final item = items[index];
              final selected =
                  index == selectedIndex.clamp(0, items.length - 1);
              return _ComposerSuggestionRow(
                selected: selected,
                icon: item.icon,
                leadingOverride: item.filePath != null
                    ? AgyFileIcon(
                        item.filePath!,
                        isDirectory: item.isDirectory,
                        size: 16,
                      )
                    : null,
                onTap: () => onSelected(item),
                onHover: () => onHoverIndex(index),
                title: item.label,
                subtitle: item.subtitle,
                category: item.category,
              );
            },
          ),
        ),
      ),
    );
  }
}

class _SlashSuggestions extends StatelessWidget {
  const _SlashSuggestions({
    super.key,
    required this.items,
    required this.selectedIndex,
    required this.maxHeight,
    required this.scrollController,
    required this.onSelected,
    required this.onHoverIndex,
  });

  final List<SlashCommandItem> items;
  final int selectedIndex;
  final double maxHeight;
  final ScrollController scrollController;
  final ValueChanged<SlashCommandItem> onSelected;
  final ValueChanged<int> onHoverIndex;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: scheme.surfaceContainerHigh,
        elevation: 4,
        shadowColor: Colors.black.withValues(alpha: 0.32),
        borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
        clipBehavior: Clip.antiAlias,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxHeight),
          child: ListView.builder(
            controller: scrollController,
            primary: false,
            shrinkWrap: true,
            itemExtent: _suggestionRowHeight(context),
            padding: const EdgeInsets.symmetric(
              vertical: _suggestionListPadding,
            ),
            itemCount: items.length,
            itemBuilder: (context, index) {
              final cmd = items[index];
              final selected =
                  index == selectedIndex.clamp(0, items.length - 1);
              return _ComposerSuggestionRow(
                selected: selected,
                icon: slashCommandIcon(cmd),
                onTap: () => onSelected(cmd),
                onHover: () => onHoverIndex(index),
                title: cmd.displayName,
                subtitle: cmd.description,
              );
            },
          ),
        ),
      ),
    );
  }
}

/// Resolves the Antigravity 2.0 icon for a slash command, skill, workflow, or MCP prompt.
IconData slashCommandIcon(SlashCommandItem cmd) {
  final name = cmd.displayName.toLowerCase();
  if (name == 'btw') return Icons.add_comment_outlined;
  if (name == 'goal' || name == 'schedule' || name == 'automation') {
    return Icons.timer_outlined;
  }
  if (name == 'browser') return Icons.language_rounded;
  if (name == 'plan' || name == 'grill-me') return Icons.checklist_rounded;
  if (name == 'compact') return Icons.compress_rounded;
  if (name == 'swarm' || name == 'teamwork') return Icons.groups_outlined;
  if (name == 'learn') return Icons.school_outlined;
  if (name == 'boost') return Icons.rocket_launch_outlined;
  if (name == 'run-workflow') return Icons.play_circle_outline_rounded;
  if (name == 'generative_ui') return Icons.widgets_outlined;
  if (name == 'agy-customizations') return Icons.tune_rounded;
  if (name == 'antigravity-guide') return Icons.menu_book_outlined;
  if (name == 'plugin') return Icons.extension_rounded;
  if (name == 'theme') return Icons.palette_outlined;
  if (cmd.category == 'mcp') return Icons.chat_bubble_outline_rounded;
  if (cmd.category == 'workflow') return Icons.account_tree_outlined;
  if (cmd.category == 'skill') return Icons.auto_awesome_outlined;
  return Icons.bolt_rounded;
}

/// TextEditingController that renders recognized slash commands (e.g. `/goal`,
/// `/plan`, `/btw`) with their inline icon directly inside the composer input,
/// replacing only the single `/` character with a 1-code-unit [WidgetSpan] so
/// cursor offsets, selection, copy/paste, and IME stay strictly 1:1.
class _ComposerTextEditingController extends TextEditingController {
  _ComposerTextEditingController({required this.resolveCommandIcon});

  final IconData? Function(String slashTokenLower) resolveCommandIcon;

  static final RegExp _slashTokenPattern = RegExp(
    r'(?:^|\s)(/([a-zA-Z0-9_:-]+))(?=\s|$)',
  );

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    required bool withComposing,
  }) {
    final text = value.text;
    if (text.isEmpty ||
        !text.contains('/') ||
        (withComposing &&
            value.isComposingRangeValid &&
            !value.composing.isCollapsed)) {
      return super.buildTextSpan(
        context: context,
        style: style,
        withComposing: withComposing,
      );
    }

    final scheme = Theme.of(context).colorScheme;
    final iconSize = (style?.fontSize ?? 14) + 1.5;
    final cmdStyle = (style ?? const TextStyle()).copyWith(
      fontWeight: FontWeight.w600,
      color: scheme.onSurface,
    );

    final children = <InlineSpan>[];
    var cursor = 0;
    var replacedAny = false;

    for (final match in _slashTokenPattern.allMatches(text)) {
      final token = match.group(1)!; // e.g. `/goal`
      final cmdName = match.group(2)!; // e.g. `goal`
      final slashIndex = match.end - token.length;
      final icon = resolveCommandIcon(token.toLowerCase());
      if (icon == null) continue;

      replacedAny = true;
      if (slashIndex > cursor) {
        children.add(
          TextSpan(text: text.substring(cursor, slashIndex), style: style),
        );
      }
      // Replace the single `/` char (length 1) with a WidgetSpan (length 1)
      // so UTF-16 character indices remain 1:1 with `value.text`.
      children.add(
        WidgetSpan(
          alignment: PlaceholderAlignment.middle,
          child: Padding(
            padding: const EdgeInsets.only(right: 3),
            child: Icon(
              icon,
              size: iconSize,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ),
      );
      children.add(TextSpan(text: cmdName, style: cmdStyle));
      cursor = match.end;
    }

    if (!replacedAny) {
      return super.buildTextSpan(
        context: context,
        style: style,
        withComposing: withComposing,
      );
    }

    if (cursor < text.length) {
      children.add(TextSpan(text: text.substring(cursor), style: style));
    }
    return TextSpan(style: style, children: children);
  }
}

class _ComposerSendButton extends StatelessWidget {
  const _ComposerSendButton({
    required this.generating,
    required this.hasContent,
    required this.sendImmediately,
    required this.useCtrlEnter,
    required this.onCancel,
    required this.onSubmit,
  });

  final bool generating;
  final bool hasContent;
  final bool sendImmediately;
  final bool useCtrlEnter;
  final VoidCallback onCancel;
  final VoidCallback? onSubmit;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final shortcut = useCtrlEnter ? 'Ctrl+Enter' : 'Enter';
    return AnimatedSwitcher(
      duration: MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : ExpressiveMotion.durationFast,
      switchInCurve: ExpressiveMotion.emphasizedDecelerate,
      switchOutCurve: ExpressiveMotion.emphasizedAccelerate,
      transitionBuilder: (child, anim) => ScaleTransition(
        scale: Tween<double>(begin: 0.82, end: 1.0).animate(anim),
        child: FadeTransition(opacity: anim, child: child),
      ),
      child: (generating && !hasContent)
          ? Tooltip(
              key: const ValueKey('btn_stop'),
              message: 'Stop generation',
              child: FilledButton(
                onPressed: onCancel,
                style: FilledButton.styleFrom(
                  backgroundColor: scheme.error,
                  foregroundColor: scheme.onError,
                  shape: ExpressiveShape.border(ExpressiveShape.small),
                  padding: EdgeInsets.zero,
                  minimumSize: Size.zero,
                  fixedSize: const Size.square(34),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  visualDensity: VisualDensity.standard,
                ),
                child: const Icon(Icons.stop_rounded, size: 18),
              ),
            )
          : Tooltip(
              key: ValueKey(generating ? 'btn_queue' : 'btn_send'),
              message: generating
                  ? (sendImmediately
                        ? 'Send immediately ($shortcut)'
                        : 'Queue message ($shortcut)')
                  : 'Send ($shortcut)',
              child: FilledButton(
                onPressed: hasContent ? onSubmit : null,
                style: FilledButton.styleFrom(
                  shape: ExpressiveShape.border(ExpressiveShape.small),
                  padding: EdgeInsets.zero,
                  minimumSize: Size.zero,
                  fixedSize: const Size.square(34),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  visualDensity: VisualDensity.standard,
                ),
                child: Icon(
                  generating
                      ? Icons.arrow_upward_rounded
                      : Icons.arrow_forward_rounded,
                  size: 18,
                ),
              ),
            ),
    );
  }
}

class _ComposerInput extends StatelessWidget {
  const _ComposerInput({
    required this.controller,
    required this.focusNode,
    required this.enabled,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final style = Theme.of(context).textTheme.bodyMedium
        ?.copyWith(height: 1.45);
    return TextField(
      controller: controller,
      focusNode: focusNode,
      minLines: 1,
      maxLines: 6,
      enabled: enabled,
      style: style,
      decoration: InputDecoration(
        hintText: 'Ask anything, @ to mention, / for actions',
        hintStyle: style?.copyWith(color: scheme.onSurfaceVariant),
        hintMaxLines: 2,
        filled: false,
        border: InputBorder.none,
        enabledBorder: InputBorder.none,
        focusedBorder: InputBorder.none,
        disabledBorder: InputBorder.none,
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(vertical: 4),
      ),
    );
  }
}

class _ConversationActionsMenu extends StatelessWidget {
  const _ConversationActionsMenu({
    required this.showTools,
    required this.hasConversation,
    required this.tools,
    required this.activeTab,
    required this.onSelected,
  });

  final bool showTools;
  final bool hasConversation;
  final Map<InspectorTab, (IconData, String)> tools;
  final InspectorTab? activeTab;
  final ValueChanged<Object> onSelected;

  @override
  Widget build(BuildContext context) {
    return PopupMenuButton<Object>(
      tooltip: 'Conversation actions',
      icon: const Icon(Icons.more_horiz_rounded, size: 16),
      popUpAnimationStyle: MediaQuery.disableAnimationsOf(context)
          ? AnimationStyle.noAnimation
          : null,
      onSelected: onSelected,
      itemBuilder: (_) => [
        if (showTools)
          for (final MapEntry(key: tab, value: (icon, label)) in tools.entries)
            PopupMenuItem(
              height: 34,
              value: tab,
              child: Row(
                children: [
                  Icon(activeTab == tab ? Icons.check_rounded : icon, size: 16),
                  const SizedBox(width: 8),
                  Expanded(child: Text(label)),
                ],
              ),
            ),
        if (hasConversation) ...[
          if (showTools) const PopupMenuDivider(),
          const PopupMenuItem(
            height: 34,
            value: 'fork',
            child: Text('Fork conversation'),
          ),
          const PopupMenuItem(
            height: 34,
            value: 'export',
            child: Text('Copy as Markdown'),
          ),
          const PopupMenuItem(
            height: 34,
            value: 'delete',
            child: Text('Delete conversation'),
          ),
        ],
      ],
    );
  }
}

class _ComposerAttachments extends StatelessWidget {
  const _ComposerAttachments({
    required this.attachments,
    required this.onRemove,
    required this.onPreview,
  });

  final List<PendingAttachment> attachments;
  final ValueChanged<int> onRemove;
  final void Function(BuildContext, PendingAttachment) onPreview;

  @override
  Widget build(BuildContext context) {
    final labelScale = MediaQuery.textScalerOf(context).scale(9) / 9;
    final tileSize = 52.0 + 12 * (labelScale - 1).clamp(0.0, 1.5);
    return SizedBox(
      height: tileSize,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: attachments.length,
        separatorBuilder: (_, _) => const SizedBox(width: 8),
        itemBuilder: (context, i) => _attachmentThumbnail(
          context,
          attachments[i],
          tileSize,
          () => onRemove(i),
        ),
      ),
    );
  }

  Widget _attachmentThumbnail(
    BuildContext context,
    PendingAttachment att,
    double size,
    VoidCallback onRemove,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final ext = p.extension(att.name).replaceFirst('.', '').toUpperCase();

    return Tooltip(
      message: att.isImage ? '${att.name} (click to preview)' : att.name,
      child: SizedBox.square(
        dimension: size,
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            Positioned.fill(
              top: 4,
              right: 4,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(11),
                child: att.isImage
                    ? Builder(
                        builder: (context) {
                          final imgBytes = decodeBase64Cached(att.base64Data);
                          if (imgBytes == null) {
                            return Container(
                              color: scheme.surfaceContainerHigh,
                              child: Icon(
                                Icons.broken_image_outlined,
                                size: 18,
                                color: scheme.onSurfaceVariant,
                              ),
                            );
                          }
                          return MouseRegion(
                            cursor: SystemMouseCursors.click,
                            child: GestureDetector(
                              onTap: () => onPreview(context, att),
                              child: Image.memory(
                                imgBytes,
                                fit: BoxFit.cover,
                                cacheHeight: boundedImageCachePxForDpr(
                                  size - 4,
                                  MediaQuery.devicePixelRatioOf(context),
                                ),
                                gaplessPlayback: true,
                              ),
                            ),
                          );
                        },
                      )
                    : Container(
                        color: scheme.surfaceContainerHigh,
                        padding: const EdgeInsets.all(4),
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            AgyFileIcon(att.name, size: 16),
                            if (ext.isNotEmpty)
                              Flexible(
                                child: Text(
                                  ext.length > 4 ? ext.substring(0, 4) : ext,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: Theme.of(context).textTheme.labelSmall
                                      ?.copyWith(
                                        fontSize: 9,
                                        fontWeight: FontWeight.w700,
                                        color: scheme.onSurfaceVariant,
                                      ),
                                ),
                              ),
                          ],
                        ),
                      ),
              ),
            ),
            Positioned(
              top: 0,
              right: 0,
              child: Material(
                color: scheme.surfaceContainerHighest,
                shape: const CircleBorder(),
                elevation: 2,
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: onRemove,
                  child: Padding(
                    padding: const EdgeInsets.all(2.5),
                    child: Icon(
                      Icons.close_rounded,
                      size: 11,
                      color: scheme.onSurface,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
