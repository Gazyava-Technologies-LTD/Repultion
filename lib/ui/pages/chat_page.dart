import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/services.dart';
import '../../l10n/strings.dart';
import '../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/agy_controller.dart';
import '../../core/diag_reporter.dart';
import '../../core/models.dart';
import '../../core/services/notifications.dart' show formatHomeGreeting;
import '../theme.dart' show agyFieldDecoration, kCodeFontFamily;
import '../widgets/agy_animated_size.dart';
import '../widgets/agy_search_field.dart';
import '../widgets/chat_step_card.dart';
import '../widgets/chat_timeline_view.dart';
import '../widgets/conversation_delete_dialog.dart';
import '../widgets/dialog_lifecycle.dart';
import '../widgets/plugin_chat_widgets.dart';
import '../widgets/ssh_host_dialog.dart';
import '../widgets/work_steps_group.dart';
import 'chat/actions.dart';
import 'chat/changes.dart';
import 'chat/heading.dart';
import 'chat/input.dart';
import 'chat/message_actions.dart';
import 'chat/timeline.dart';
import 'chat/timeline_index.dart';
import 'inspector_panel.dart';

export 'chat/attachments.dart'
    show kMaxAttachmentBytes, readPendingAttachmentsFromPaths;
export 'chat/suggestions.dart' show slashCommandIcon;

/// Conversation timeline and composer, including the new-draft welcome screen.
class ChatPage extends StatefulWidget {
  const ChatPage({
    super.key,
    required this.controller,
    required this.sidebarCollapsed,
    required this.onToggleSidebar,
    required this.inspectorOpen,
    required this.inspectorTab,
    this.overviewOpen = false,
    required this.onOpenInspectorTab,
    this.onOpenBackgroundTask,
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
  final bool overviewOpen;
  final ValueChanged<InspectorTab> onOpenInspectorTab;
  final ValueChanged<String?>? onOpenBackgroundTask;
  final ValueChanged<String>? onOpenReviewFile;
  final VoidCallback? onOpenPlugins;
  final ValueChanged<String>? onOpenCustomization;
  final void Function(String sidecarId, String viewPath)? onOpenSidecar;
  final ValueChanged<String>? onOpenConversation;
  final OpenMcpAppCallback? onOpenMcpAppInSidePane;

  @override
  State<ChatPage> createState() => _ChatPageHostState();
}

typedef _ChatChromeState = ({
  bool sidebarCollapsed,
  bool inspectorOpen,
  InspectorTab inspectorTab,
  bool overviewOpen,
});

class _ChatPageHostState extends State<ChatPage> {
  // The shell still listens to the shared conversation slice. Keeping
  // `_content` stable and routing shell chrome flags through `_chromeState`
  // ensures toggling Sidebar, Review, Inspector, or Overview only rebuilds the
  // 44px top bar instead of re-building and re-laying out the full timeline.
  late final ValueNotifier<_ChatChromeState> _chromeState = ValueNotifier(
    _snapshot(),
  );
  _ChatPageContent? _content;

  _ChatChromeState _snapshot() => (
    sidebarCollapsed: widget.sidebarCollapsed,
    inspectorOpen: widget.inspectorOpen,
    inspectorTab: widget.inspectorTab,
    overviewOpen: widget.overviewOpen,
  );

  @override
  void didUpdateWidget(covariant ChatPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      _content = null;
    }
    final next = _snapshot();
    if (_chromeState.value != next) {
      _chromeState.value = next;
    }
  }

  @override
  void dispose() {
    _chromeState.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _content ??= _ChatPageContent(
    controller: widget.controller,
    currentPage: () => widget,
    chromeState: _chromeState,
  );
}

class _ChatPageContent extends StatefulWidget {
  const _ChatPageContent({
    required this.controller,
    required this.currentPage,
    required this.chromeState,
  });

  final AgyController controller;
  final ChatPage Function() currentPage;
  final ValueListenable<_ChatChromeState> chromeState;

  @override
  State<_ChatPageContent> createState() => _ChatPageState();
}

class _ChatPageState extends State<_ChatPageContent> {
  ChatPage get _page => widget.currentPage();
  final _composer = GlobalKey<ChatComposerState>();
  final _timelineViewKey = GlobalKey<ChatTimelineViewState>();
  final _timeline = TimelineIndex();
  final TextEditingController _chatSearchCtrl = TextEditingController();
  final FocusNode _chatSearchFocusNode = FocusNode();
  FocusNode? _focusBeforeChatSearch;
  bool _chatSearchOpen = false;
  String _chatSearchQuery = '';
  final _scrollCtrl = SmoothScrollController(keepScrollOffset: false);
  String? _lastCascadeId;
  late int _lastNewDraftRevision;
  late int _homeGreetingIndex;
  final _showScrollToBottom = ValueNotifier<bool>(false);
  int _conversationSelectionRevision = 0;
  int _userScrollRevision = 0;
  int _turnNavigationRevision = 0;
  final Set<int> _expandedTurnChangeSteps = {};
  int _layoutBuildToken = 0;
  double _currentMaxWidth = 0;
  (int, double, bool, double, double, double)? _cachedLayoutKey;
  Widget? _cachedLayoutChild;
  @override
  void initState() {
    super.initState();
    final ctrl = widget.controller;
    _lastCascadeId = ctrl.activeCascadeId;
    _lastNewDraftRevision = ctrl.newDraftRevision;
    _homeGreetingIndex = ctrl.consumeHomeGreetingIndex();
    _scrollCtrl.addListener(_onScrollChanged);
    ctrl.mainConversationChanges.addListener(_syncSelection);
    ctrl.draftChanges.addListener(_syncSelection);
  }

  @override
  void didUpdateWidget(covariant _ChatPageContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller == widget.controller) return;
    oldWidget.controller.mainConversationChanges.removeListener(_syncSelection);
    oldWidget.controller.draftChanges.removeListener(_syncSelection);
    widget.controller.mainConversationChanges.addListener(_syncSelection);
    widget.controller.draftChanges.addListener(_syncSelection);
    _homeGreetingIndex = widget.controller.consumeHomeGreetingIndex();
    _conversationSelectionRevision++;
    _turnNavigationRevision++;
    _showScrollToBottom.value = false;
    _clearTimelineCache();
    _syncSelection();
  }

  void _syncSelection() {
    final ctrl = widget.controller;
    final id = ctrl.activeCascadeId;
    final revision = ctrl.newDraftRevision;
    final changedConversation =
        id != _lastCascadeId ||
        (id == null && revision != _lastNewDraftRevision);
    _lastCascadeId = id;
    _lastNewDraftRevision = revision;
    if (changedConversation) {
      if (id == null) {
        _homeGreetingIndex = ctrl.consumeHomeGreetingIndex();
      }
      _conversationSelectionRevision++;
      _turnNavigationRevision++;
      _clearTimelineCache();
      _showScrollToBottom.value = false;
      _focusBeforeChatSearch = null;
      setState(() {
        _chatSearchOpen = false;
        _chatSearchQuery = '';
      });
      _chatSearchCtrl.clear();
    }
  }

  void _clearTimelineCache() {
    _timeline.clear();
    _expandedTurnChangeSteps.clear();
  }

  void _onScrollChanged() {
    if (_scrollCtrl.positions.length != 1) return;
    final pos = _scrollCtrl.position;
    _showScrollToBottom.value = pos.pixels > 220;
    // Timeline is reversed (0 = bottom/latest, maxScrollExtent = top/oldest):
    // auto-paginate older steps when scrolling near the top edge.
    if (pos.maxScrollExtent > 0 &&
        pos.pixels >= pos.maxScrollExtent - 320 &&
        !_scrollCtrl.isThumbDragActive) {
      final ctrl = widget.controller;
      if (ctrl.hasOlderSteps &&
          !ctrl.loadingOlderSteps &&
          !ctrl.loadingConversation) {
        unawaited(ctrl.loadOlderTrajectorySteps(pageSize: 100));
      }
    }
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

  @override
  void dispose() {
    widget.controller.mainConversationChanges.removeListener(_syncSelection);
    widget.controller.draftChanges.removeListener(_syncSelection);
    _scrollCtrl.removeListener(_onScrollChanged);
    _chatSearchCtrl.dispose();
    _chatSearchFocusNode.dispose();
    _scrollCtrl.dispose();
    _showScrollToBottom.dispose();
    super.dispose();
  }

  Future<void> _sendMessage(
    String text,
    List<PendingAttachment> staged, {
    bool forceImmediate = false,
  }) async {
    final ctrl = widget.controller;
    final conversation = _lastCascadeId;
    final selectionRevision = _conversationSelectionRevision;
    final userScrollRevision = _userScrollRevision;
    await ctrl.sendMessage(
      text,
      attachments: staged,
      forceImmediate: forceImmediate,
    );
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

  AgyController? _slicesController;
  bool? _slicesIncludeSidebar;
  Listenable? _mergedSlices;
  Listenable? _mergedTimelineSlices;

  /// Slice listenable for the composer slot.
  /// `ChatComposer` reads fields across these slices directly without an outer
  /// `ListenableBuilder` of its own:
  /// - `mainConversationChanges`: `isEmptyDraft`, `showOpenElsewhereBanner`,
  ///   `activeIsRunning`, `activeExecutionStatus`, `activeGenerating`,
  ///   `queuedMessages`, `creatingConversation`.
  /// - `serverChanges`: `selectedModelOption`, `models`, `quotaGroups`,
  ///   `serverStatus`, `authStatus`, remote/cloud status.
  /// - `settingsChanges`: `conversationMaxWidth`,
  ///   `effectivePermissionPreset`, `sendKeyMode`, `queuedMessageDelivery`.
  /// - `workspaceChanges` / `sidebarChanges` (when drafting): `draftProject`,
  ///   `visibleProjects`, `vcsState.currentRef`, mention candidates.
  /// - `extensionsChanges`: `mcpServersNeedingAuth`, slash/mention candidates.
  /// `draftChanges` is intentionally excluded so keystrokes only rebuild inside
  /// `ChatComposer`.
  void _ensureChatSlices(AgyController ctrl) {
    final includeSidebar = ctrl.activeCascadeId == null;
    if (!identical(_slicesController, ctrl) ||
        _slicesIncludeSidebar != includeSidebar ||
        _mergedSlices == null ||
        _mergedTimelineSlices == null) {
      _slicesController = ctrl;
      _slicesIncludeSidebar = includeSidebar;
      _mergedSlices = Listenable.merge([
        ctrl.mainConversationChanges,
        ctrl.serverChanges,
        ctrl.settingsChanges,
        ctrl.workspaceChanges,
        ctrl.extensionsChanges,
        if (includeSidebar) ctrl.sidebarChanges,
      ]);
      // The timeline body does not read workspace or extension slices while
      // viewing an open conversation (top-bar diff count subscribes locally),
      // avoiding full timeline rebuilds during file edits, git watches, and
      // plugin/MCP updates.
      _mergedTimelineSlices = Listenable.merge([
        ctrl.mainConversationChanges,
        ctrl.serverChanges,
        ctrl.settingsChanges,
        if (includeSidebar) ctrl.workspaceChanges,
        if (includeSidebar) ctrl.sidebarChanges,
      ]);
    }
  }

  Listenable _chatSlices(AgyController ctrl) {
    _ensureChatSlices(ctrl);
    return _mergedSlices!;
  }

  Listenable _timelineSlices(AgyController ctrl) {
    _ensureChatSlices(ctrl);
    return _mergedTimelineSlices!;
  }

  /// Short-circuits before reading `activeVisibleSteps` when a conversation is
  /// already open or loading so stream ticks in `_buildComposerSlot` avoid
  /// touching step lists.
  bool _isEmptyDraft(AgyController ctrl) =>
      ctrl.activeCascadeId == null &&
      !ctrl.loadingConversation &&
      ctrl.activeVisibleSteps.isEmpty;

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    final slices = _chatSlices(ctrl);
    final timelineSlices = _timelineSlices(ctrl);
    final scheme = Theme.of(context).colorScheme;
    final layoutBuildToken = ++_layoutBuildToken;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyF, control: true): () {
          if (!_isEmptyDraft(ctrl)) {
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
        builder: (context, constraints) {
          _currentMaxWidth = constraints.maxWidth;
          final horizontalInset = constraints.maxWidth < 480
              ? ExpressiveSpacing.medium
              : ExpressiveSpacing.extraLarge;
          final contentThreshold =
              ctrl.settings.conversationMaxWidth + 2 * horizontalInset;
          final fitsFullContent = constraints.maxWidth >= contentThreshold;
          // While side panels slide open/closed on wide windows, keep the chat
          // subtree cached so LayoutBuilder does not rebuild the full timeline
          // and composer on every animation frame.
          final widthBucket = fitsFullContent
              ? -1.0
              : (constraints.maxWidth / 8).floorToDouble();
          final windowSize = MediaQuery.sizeOf(context);
          final layoutKey = (
            layoutBuildToken,
            widthBucket,
            horizontalInset == ExpressiveSpacing.medium,
            constraints.maxHeight,
            windowSize.width,
            windowSize.height,
          );
          if (_cachedLayoutKey == layoutKey && _cachedLayoutChild != null) {
            return _cachedLayoutChild!;
          }
          final maxHeight = constraints.maxHeight;
          final child = Stack(
            fit: StackFit.expand,
            children: [
              // Anchor the ambient GLSL backdrop to windowSize inside a
              // ClipRect + OverflowBox so sliding Sidebar or Inspector never
              // resizes its RepaintBoundary FBO or re-executes the fragment
              // shader across millions of pixels every animation frame.
              Positioned.fill(
                child: ClipRect(
                  child: OverflowBox(
                    alignment: Alignment.topLeft,
                    minWidth: windowSize.width,
                    maxWidth: windowSize.width,
                    minHeight: windowSize.height,
                    maxHeight: windowSize.height,
                    child: IgnorePointer(
                      child: ListenableBuilder(
                        listenable: ctrl.mainConversationChanges,
                        builder: (context, _) => _ChatAmbientBackdrop(
                          brightness: scheme.brightness,
                          surface: scheme.surface,
                          primary: scheme.primary,
                          tertiary: scheme.tertiary,
                          isEmptyDraft: _isEmptyDraft(ctrl),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              Column(
                children: [
                  Expanded(
                    child: ListenableBuilder(
                      listenable: timelineSlices,
                      builder: (context, _) => _buildPage(
                        context,
                        ctrl,
                        BoxConstraints(
                          maxWidth: _currentMaxWidth,
                          maxHeight: maxHeight,
                        ),
                        horizontalInset,
                      ),
                    ),
                  ),
                  _buildComposerSlot(
                    ctrl,
                    slices,
                    BoxConstraints(
                      maxWidth: _currentMaxWidth,
                      maxHeight: maxHeight,
                    ),
                    horizontalInset,
                  ),
                ],
              ),
            ],
          );
          _cachedLayoutKey = layoutKey;
          return _cachedLayoutChild = child;
        },
      ),
    );
  }

  Widget _buildComposerSlot(
    AgyController ctrl,
    Listenable slices,
    BoxConstraints constraints,
    double horizontalInset,
  ) {
    return ListenableBuilder(
      listenable: slices,
      builder: (context, _) {
        final isEmptyDraft = _isEmptyDraft(ctrl);
        final contentWidth = ctrl.settings.conversationMaxWidth;
        final hasInlineRunningTaskLink =
            !ctrl.activeGenerating &&
            (ctrl.activeBackgroundTaskCount > 0 || ctrl.activeGoalCount > 0) &&
            ctrl.activeVisibleSteps.any(
              (s) => s.kind == ChatStepKind.plannerResponse,
            );
        return Padding(
          padding: EdgeInsets.fromLTRB(horizontalInset, 4, horizontalInset, 16),
          child: Center(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: isEmptyDraft ? 780 : contentWidth,
                maxHeight: constraints.maxHeight * 0.72,
              ),
              child: RepaintBoundary(
                child: ChatComposer(
                  key: _composer,
                  controller: ctrl,
                  onSend: _sendMessage,
                  onSendImmediately: (text, staged) =>
                      _sendMessage(text, staged, forceImmediate: true),
                  onOpenPlugins: () => _page.onOpenPlugins?.call(),
                  onOpenBackgroundTask: _page.onOpenBackgroundTask,
                  hasInlineRunningTaskLink: hasInlineRunningTaskLink,
                  isEmptyDraft: isEmptyDraft,
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildPage(
    BuildContext context,
    AgyController ctrl,
    BoxConstraints constraints,
    double horizontalInset,
  ) {
    final steps = ctrl.activeVisibleSteps;
    if (steps.isEmpty) _clearTimelineCache();

    final isEmptyDraft =
        ctrl.activeCascadeId == null &&
        !ctrl.loadingConversation &&
        steps.isEmpty;

    return _buildChatBody(
      context,
      ctrl,
      steps,
      constraints,
      horizontalInset,
      isEmptyDraft: isEmptyDraft,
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
    BoxConstraints constraints,
    double horizontalInset, {
    required bool isEmptyDraft,
  }) {
    final contentWidth = ctrl.settings.conversationMaxWidth;
    final showSearch = _chatSearchOpen && !isEmptyDraft;
    final entries = isEmptyDraft || steps.isEmpty
        ? const <ChatTimelineEntry>[]
        : _timeline.entries(steps, ctrl.activeSteps, _chatSearchQuery);
    final matchCountLabel = entries.isEmpty
        ? context.tr('0 matches')
        : '${entries.length} ${entries.length == 1 ? 'match' : 'matches'}';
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
                              hintText: context.tr('Search in conversation…'),
                              onChanged: (value) => setState(() {
                                _chatSearchQuery = value.trim().toLowerCase();
                              }),
                            ),
                          ),
                          if (_chatSearchQuery.isNotEmpty) ...[
                            const SizedBox(width: 8),
                            Semantics(
                              liveRegion: true,
                              child: Text(
                                matchCountLabel,
                                maxLines: 1,
                                style: Theme.of(context).textTheme.labelSmall
                                    ?.copyWith(
                                      color: Theme.of(
                                        context,
                                      ).colorScheme.onSurfaceVariant,
                                      fontFeatures: const [
                                        FontFeature.tabularFigures(),
                                      ],
                                    ),
                              ),
                            ),
                          ],
                          const SizedBox(width: 4),
                          IconButton(
                            tooltip: context.tr('Close search (Esc)'),
                            onPressed: _closeChatSearch,
                            icon: const Icon(Symbols.close_rounded, size: 16),
                          ),
                        ],
                      ),
                    ),
                  ),
                )
              : const SizedBox.shrink(),
        ),
        if (!isEmptyDraft &&
            ctrl.activeConversationSummary?.battleModeInfo?.isActive == true)
          _buildBattleModeBanner(
            context,
            ctrl,
            ctrl.activeConversationSummary!,
            horizontalInset,
          ),
        Expanded(
          child: isEmptyDraft
              ? _buildEmptyHero(context, ctrl)
              : _buildTimeline(
                  context,
                  ctrl,
                  steps,
                  entries,
                  horizontalInset,
                  math.min(
                    contentWidth,
                    constraints.maxWidth - 2 * horizontalInset,
                  ),
                ),
        ),
      ],
    );
  }

  Widget _buildBattleModeBanner(
    BuildContext context,
    AgyController ctrl,
    ConversationSummary summary,
    double horizontalInset,
  ) {
    final info = summary.battleModeInfo;
    if (info == null || !info.isActive) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final parentWs = summary.workspaceUris.firstOrNull ?? '';

    Future<void> showArmDiff(String armId, String armWs, String label) async {
      final changes = await ctrl.getBattleWorktreeDiff(
        armWorkspaceUri: armWs,
        parentWorkspaceUri: parentWs,
      );
      if (!context.mounted) return;
      await showManagedDialog<void>(
        context: context,
        builder: (dCtx) => AlertDialog(
          title: Text(dCtx.tr('Worktree diff: {0}', [label])),
          content: SizedBox(
            width: 440,
            child: changes.isEmpty
                ? Text(dCtx.tr('No worktree file changes yet.'))
                : ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 280),
                    child: ListView.builder(
                      shrinkWrap: true,
                      itemCount: changes.length,
                      itemBuilder: (_, i) {
                        final c = changes[i];
                        return Padding(
                          padding: const EdgeInsets.symmetric(vertical: 2),
                          child: Text(
                            '${c.status}  ${c.path}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: textTheme.bodySmall?.copyWith(
                              fontFamily: kCodeFontFamily,
                            ),
                          ),
                        );
                      },
                    ),
                  ),
          ),
          actions: [
            TextButton(
              onPressed: () => popRouteOnce(dCtx),
              child: Text(dCtx.tr('Close')),
            ),
          ],
        ),
      );
    }

    return Padding(
      padding: EdgeInsets.fromLTRB(horizontalInset, 4, horizontalInset, 6),
      child: Center(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: ctrl.settings.conversationMaxWidth,
          ),
          child: Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
              color: scheme.secondaryContainer.withValues(alpha: 0.45),
              borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
              border: Border.all(
                color: scheme.outlineVariant.withValues(alpha: 0.5),
              ),
            ),
            child: Wrap(
              spacing: 8,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Icon(Symbols.swords_rounded, size: 16, color: scheme.primary),
                Text(
                  context.tr('Best of N ({0})', [
                    info.childrenConversationIds.length,
                  ]),
                  style: textTheme.labelMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                    color: scheme.onSurface,
                  ),
                ),
                for (var i = 0; i < info.childrenConversationIds.length; i++)
                  Builder(
                    builder: (context) {
                      final armId = info.childrenConversationIds[i];
                      final armSummary = ctrl.conversations
                          .where((c) => c.cascadeId == armId)
                          .firstOrNull;
                      final armLabel =
                          (armSummary?.title.isNotEmpty == true &&
                              armSummary!.title != 'New Conversation')
                          ? armSummary.title
                          : context.tr('Variant {0}', [i + 1]);
                      final armWs =
                          armSummary?.workspaceUris.firstOrNull ?? '';
                      return Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: scheme.surfaceContainerHigh,
                          borderRadius: ExpressiveShape.radius(
                            ExpressiveShape.small,
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            InkWell(
                              onTap: () => unawaited(
                                ctrl.openSplitConversation(armId),
                              ),
                              borderRadius: ExpressiveShape.radius(
                                ExpressiveShape.extraSmall,
                              ),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 4,
                                  vertical: 2,
                                ),
                                child: Text(
                                  armLabel,
                                  style: textTheme.labelSmall?.copyWith(
                                    color: scheme.onSurface,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                              ),
                            ),
                            if (armWs.isNotEmpty && parentWs.isNotEmpty)
                              IconButton(
                                tooltip: context.tr('Compare worktree diff'),
                                visualDensity: VisualDensity.compact,
                                constraints: const BoxConstraints.tightFor(
                                  width: 24,
                                  height: 24,
                                ),
                                padding: EdgeInsets.zero,
                                iconSize: 14,
                                onPressed: () =>
                                    unawaited(showArmDiff(armId, armWs, armLabel)),
                                icon: const Icon(Symbols.difference_rounded),
                              ),
                            IconButton(
                              tooltip: context.tr('Pick winner'),
                              visualDensity: VisualDensity.compact,
                              constraints: const BoxConstraints.tightFor(
                                width: 24,
                                height: 24,
                              ),
                              padding: EdgeInsets.zero,
                              iconSize: 14,
                              onPressed: () => unawaited(
                                ctrl.endBattleMode(
                                  sourceConversationId: summary.cascadeId,
                                  winnerConversationId: armId,
                                ),
                              ),
                              icon: Icon(
                                Symbols.check_circle_rounded,
                                color: scheme.primary,
                              ),
                            ),
                            if (info.childrenConversationIds.length > 1)
                              IconButton(
                                tooltip: context.tr('Eliminate variant'),
                                visualDensity: VisualDensity.compact,
                                constraints: const BoxConstraints.tightFor(
                                  width: 24,
                                  height: 24,
                                ),
                                padding: EdgeInsets.zero,
                                iconSize: 14,
                                onPressed: () => unawaited(
                                  ctrl.eliminateBattleModeArm(
                                    sourceConversationId: summary.cascadeId,
                                    eliminatedConversationId: armId,
                                  ),
                                ),
                                icon: const Icon(Symbols.close_rounded),
                              ),
                          ],
                        ),
                      );
                    },
                  ),
                TextButton(
                  onPressed: () => unawaited(
                    ctrl.endBattleMode(
                      sourceConversationId: summary.cascadeId,
                      endType: 'BATTLE_END_TYPE_KILL',
                      mergeStrategy: 'MERGE_STRATEGY_DISCARD',
                    ),
                  ),
                  child: Text(context.tr('Cancel battle')),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildTopBar(
    BuildContext context,
    AgyController ctrl, {
    required bool isEmptyDraft,
  }) {
    return ListenableBuilder(
      listenable: ctrl.workspaceChanges,
      builder: (context, _) => ValueListenableBuilder<_ChatChromeState>(
        valueListenable: widget.chromeState,
        builder: (context, chrome, _) => _buildTopBarContent(
          context,
          ctrl,
          chrome,
          isEmptyDraft: isEmptyDraft,
        ),
      ),
    );
  }

  Widget _buildTopBarContent(
    BuildContext context,
    AgyController ctrl,
    _ChatChromeState chrome, {
    required bool isEmptyDraft,
  }) {
    if (isEmptyDraft) {
      if (!chrome.sidebarCollapsed) {
        return const SizedBox(height: 8);
      }
      return Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 14, 4),
        child: Row(
          children: [
            IconButton(
              tooltip: context.tr('Expand sidebar (Ctrl+B)'),
              onPressed: () => _page.onToggleSidebar(),
              icon: const Icon(Symbols.view_sidebar_rounded, size: 19),
            ),
          ],
        ),
      );
    }

    bool isCurrentController() =>
        mounted && identical(widget.controller, ctrl);
    final cascadeId = ctrl.activeCascadeId;
    final active = ctrl.activeConversationSummary;
    final projectName = active?.workspaceName.isNotEmpty == true
        ? active!.workspaceName
        : (ctrl.draftProject?.name ?? '');
    final contextUsage = ctrl.settings.showContextWindow
        ? ctrl.activeContextUsage
        : null;
    final taskTiming = _timeline.taskTiming(
      ctrl.activeSteps,
      fallbackCreatedAt: active?.createdTime,
      fallbackLastModifiedAt: active?.lastModifiedTime,
    );
    final tools = {
      InspectorTab.files: (
        Symbols.folder_copy_rounded,
        context.tr('Files & Editor'),
      ),
      InspectorTab.diffs: (
        Symbols.difference_rounded,
        context.tr('Changes & Diffs'),
      ),
      InspectorTab.terminal: (Symbols.terminal_rounded, context.tr('Terminal')),
      InspectorTab.swarm: (Symbols.hub_rounded, context.tr('Swarm')),
      InspectorTab.sidecars: (
        Symbols.devices_other_rounded,
        context.tr('Device Hub & Compose Preview'),
      ),
      if (ctrl.settings.memrovaEnabled)
        InspectorTab.memrova: (Symbols.neurology_rounded, 'Memrova'),
    };

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 4),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final showTools = !ctrl.isKnowledgeLayout;
          final labelScale = MediaQuery.textScalerOf(context).scale(14) / 14;
          final showFullContext =
              constraints.maxWidth >= 450 + 380 * labelScale;
          return Row(
            children: [
              if (chrome.sidebarCollapsed)
                IconButton(
                  tooltip: context.tr('Expand sidebar (Ctrl+B)'),
                  onPressed: () => _page.onToggleSidebar(),
                  icon: const Icon(Symbols.view_sidebar_rounded, size: 19),
                ),
              Expanded(
                child: ConversationHeading(
                  projectName: projectName,
                  active: active,
                  contextUsage: contextUsage,
                  showFullContext: showFullContext,
                  taskTiming: taskTiming,
                  isRunning: ctrl.activeIsRunning,
                  conversationUsage: ctrl.conversationTokenUsage,
                  activeSshRemote: ctrl.activeRemote,
                  onTapSshRemote: () =>
                      unawaited(showSshHostConnectDialog(context, ctrl)),
                  onTapProject: projectName.isNotEmpty
                      ? () {
                          final matched = ctrl.visibleProjects
                              .where(
                                (p) =>
                                    p.name == projectName ||
                                    (active != null &&
                                        active.workspaceUris.any(
                                          p.workspaceUris.contains,
                                        )),
                              )
                              .firstOrNull;
                          ctrl.startNewDraft(
                            preserveDraft: true,
                            project: matched ?? ctrl.draftProject,
                          );
                        }
                      : null,
                  onTapTitle: active != null
                      ? () => unawaited(_renameActiveConversation(ctrl, active))
                      : null,
                ),
              ),
              if (cascadeId != null || showTools)
                ConversationActionsMenu(
                  controller: ctrl,
                  showTools: showTools,
                  hasConversation: cascadeId != null,
                  tools: tools,
                  activeTab: chrome.inspectorOpen ? chrome.inspectorTab : null,
                  onSelected: (action) async {
                    if (action is InspectorTab) {
                      _page.onOpenInspectorTab(action);
                    } else if (cascadeId != null) {
                      if (action == 'fork') {
                        await ctrl.forkConversation(cascadeId);
                      } else if (action == 'share') {
                        final shareUrl = await ctrl.createTrajectoryShare(
                          cascadeId,
                        );
                        if (shareUrl != null && shareUrl.isNotEmpty) {
                          await Clipboard.setData(
                            ClipboardData(text: shareUrl),
                          );
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(
                                  context.tr('Share link copied'),
                                ),
                                duration: const Duration(seconds: 2),
                              ),
                            );
                          }
                        } else if (context.mounted && ctrl.lastError != null) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text(ctrl.lastError!),
                              duration: const Duration(seconds: 3),
                            ),
                          );
                        }
                      } else if (action == 'export') {
                        final md = await ctrl.exportConversationMarkdown(
                          cascadeId,
                        );
                        if (md != null && md.isNotEmpty) {
                          await Clipboard.setData(ClipboardData(text: md));
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(
                                  context.tr('Conversation copied as Markdown'),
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
                              context.tr('This conversation will be permanently deleted.'),
                          isSourceCurrent: isCurrentController,
                        );
                      }
                    }
                  },
                ),
              if (showTools) ...[
                const SizedBox(width: 4),
                Badge(
                  isLabelVisible: ctrl.activeDiffs.isNotEmpty,
                  label: Text('${ctrl.activeDiffs.length}'),
                  child: _topActionPill(
                    context,
                    icon: Symbols.dashboard_rounded,
                    tooltip: context.tr('Overview'),
                    active:
                        chrome.overviewOpen ||
                        (chrome.inspectorOpen &&
                            chrome.inspectorTab == InspectorTab.overview),
                    onTap: () => _page.onOpenInspectorTab(InspectorTab.overview),
                  ),
                ),
                const SizedBox(width: 4),
                _topActionPill(
                  context,
                  icon: Symbols.vertical_split_rounded,
                  tooltip: context.tr('Toggle inspector'),
                  active:
                      chrome.inspectorOpen &&
                      chrome.inspectorTab != InspectorTab.overview,
                  onTap: () => _page.onOpenInspectorTab(
                    chrome.inspectorTab == InspectorTab.overview
                        ? InspectorTab.files
                        : chrome.inspectorTab,
                  ),
                ),
              ],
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
        shape: ExpressiveShape.border(ExpressiveShape.full),
      ),
      icon: Icon(icon),
    );
  }

  Widget _buildEmptyHero(BuildContext context, AgyController ctrl) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final greeting = formatHomeGreeting(
      language: context.uiLanguage,
      userName: ctrl.authStatus.userName,
      index: _homeGreetingIndex,
    );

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
                              child: AgyLoadingIndicator(
                                size: 42,
                                color: scheme.primary,
                              ),
                            )
                          : DecoratedBox(
                              key: const ValueKey('emblem'),
                              decoration: ShapeDecoration(
                                color: scheme.primaryContainer,
                                shape: RoundedRectangleBorder(
                                  borderRadius: ExpressiveShape.radius(
                                    emblemSize * 0.28,
                                  ),
                                ),
                              ),
                              child: Center(
                                child: CustomPaint(
                                  size: Size.square(emblemSize * 0.57),
                                  painter: AntigravityEmblemPainter(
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
                              ? context.tr('Connecting to Antigravity…')
                              : context.tr('Antigravity server is offline')),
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
                      icon: const Icon(Symbols.play_arrow_rounded),
                      label: Text(
                        context.tr('Start language_server'),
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

  Widget _buildTimeline(
    BuildContext context,
    AgyController ctrl,
    List<ChatStep> steps,
    List<ChatTimelineEntry> entries,
    double horizontalInset,
    double contentWidth,
  ) {
    if (steps.isEmpty) {
      return TimelineEmptyState(loading: ctrl.loadingConversation);
    }

    if (_chatSearchQuery.isNotEmpty && entries.isEmpty) {
      return TimelineEmptyState(loading: false, message: context.tr('No matches'));
    }

    void openFileInInspector(String uri) {
      ctrl.openFile(uri);
      if (!_page.inspectorOpen || _page.inspectorTab != InspectorTab.files) {
        _page.onOpenInspectorTab(InspectorTab.files);
      }
    }

    void openFile(String uri) {
      if (isUrlArtifactUri(uri)) {
        unawaited(
          ctrl
              .openUrlArtifact(uri)
              .then((opened) {
                if (!opened && mounted) openFileInInspector(uri);
              })
              .catchError((Object e, StackTrace st) {
                reportCaughtError('OPEN_URL_ARTIFACT', e, st, 'DEBUG');
                if (mounted) openFileInInspector(uri);
              }),
        );
        return;
      }
      openFileInInspector(uri);
    }

    final textScale = MediaQuery.textScalerOf(context).scale(14) / 14;
    bool isFinalTurnResponse(int entryIndex) =>
        entries[entryIndex].step?.kind == ChatStepKind.plannerResponse &&
        (entryIndex == entries.length - 1 ||
            entries[entryIndex + 1].step?.kind == ChatStepKind.userInput);
    int? latestFinalResponseEntryIndex;
    var lastUserEntryIndex = -1;
    for (var i = entries.length - 1; i >= 0; i--) {
      if (latestFinalResponseEntryIndex == null && isFinalTurnResponse(i)) {
        latestFinalResponseEntryIndex = i;
      }
      if (lastUserEntryIndex == -1 &&
          entries[i].step?.kind == ChatStepKind.userInput) {
        lastUserEntryIndex = i;
      }
      if (latestFinalResponseEntryIndex != null && lastUserEntryIndex != -1) {
        break;
      }
    }
    final bgRunningCount = ctrl.activeBackgroundTaskCount;
    final activeGoalCount = ctrl.activeGoalCount;
    final showInlineRunningTaskLink =
        !ctrl.activeGenerating &&
        (bgRunningCount > 0 || activeGoalCount > 0) &&
        latestFinalResponseEntryIndex != null;
    return Column(
      children: [
        if (ctrl.hasOlderSteps)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Center(
              child: TextButton.icon(
                key: const ValueKey('load_older_steps_button'),
                onPressed: ctrl.loadingOlderSteps
                    ? null
                    : () => unawaited(ctrl.loadOlderTrajectorySteps()),
                icon: ctrl.loadingOlderSteps
                    ? const SizedBox.square(
                        dimension: 14,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          padding: EdgeInsets.zero,
                        ),
                      )
                    : const Icon(Symbols.history_rounded, size: 15),
                label: Text(
                  context.tr('Load earlier messages ({0})', [
                    ctrl.activeEarliestLoadedStepIndex,
                  ]),
                ),
              ),
            ),
          ),
        Expanded(
          child: Stack(
            children: [
              ChatTimelineView(
          key: _timelineViewKey,
          scopeId: (ctrl.activeCascadeId, _conversationSelectionRevision),
          scrollController: _scrollCtrl,
          padding: EdgeInsets.fromLTRB(
            horizontalInset,
            14,
            horizontalInset,
            16,
          ),
          maxContentWidth: ctrl.settings.conversationMaxWidth,
          entryIds: _timeline.reversedIds(entries),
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
            // Intermediate progress messages share the final response’s actions.
            final showActionBar = isFinalTurnResponse(entryIndex);
            final turnChanges = showActionBar
                ? _timeline.changesFor(entry.step!.index)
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
                            conversationRunning: ctrl.activeIsRunning,
                            focusTitle: entry.focusTitle,
                            phaseEndAt: entry.phaseEndAt,
                            onOpenFile: openFile,
                          )
                        : ChatStepCard(
                            step: entry.step!,
                            showThinking: ctrl.settings.showThinking,
                            codeFontSize: ctrl.settings.codeFontSize,
                            conversationRunning: ctrl.activeIsRunning,
                            showActionBar: showActionBar,
                            controller: ctrl,
                            tokenUsage: showActionBar
                                ? ctrl.turnTokenUsageForStep(entry.step!.index)
                                : null,
                            turnTiming: showActionBar
                                ? ctrl.turnElapsedForStep(entry.step!.index)
                                : null,
                            turnFooter: _buildTurnFooter(
                              context,
                              ctrl,
                              steps: steps,
                              step: entry.step!,
                              stepIndex: entry.step!.index,
                              turnChanges: turnChanges,
                              showRunningTasks:
                                  showInlineRunningTaskLink &&
                                  entryIndex == latestFinalResponseEntryIndex,
                              runningTaskCount: bgRunningCount,
                              activeGoalCount: activeGoalCount,
                              onOpenArtifact: openFile,
                            ),
                            onOpenFile: openFile,
                            onOpenCustomization: _page.onOpenCustomization,
                            onOpenSidecar: _page.onOpenSidecar,
                            onOpenConversation: _page.onOpenConversation,
                            onOpenMcpAppInSidePane:
                                _page.onOpenMcpAppInSidePane,
                            cascadeId: ctrl.activeCascadeId,
                            onAddToChat: (quote) {
                              final quoted = quote
                                  .split('\n')
                                  .map((l) => '> $l')
                                  .join('\n');
                              _composer.currentState?.insertInputPrefix(
                                '$quoted\n\n',
                              );
                            },
                            onApproveInteraction: () => handleInteraction(
                              ctrl,
                              entry.step!,
                              allow: true,
                              cascadeId: ctrl.activeCascadeId,
                            ),
                            onRejectInteraction: () => handleInteraction(
                              ctrl,
                              entry.step!,
                              allow: false,
                              cascadeId: ctrl.activeCascadeId,
                            ),
                            interactionBusy: ctrl.isInteractionPending(
                              ctrl.activeCascadeId,
                              entry.step!.index,
                            ),
                            interactionAnswered: ctrl.isInteractionAnswered(
                              ctrl.activeCascadeId,
                              entry.step!.index,
                            ),
                            onSubmitAskQuestion:
                                (responses, {bool cancelled = false}) =>
                                    unawaited(
                                      ctrl.submitAskQuestion(
                                        entry.step!.index,
                                        responses,
                                        cancelled: cancelled,
                                        cascadeId: ctrl.activeCascadeId,
                                      ),
                                    ),
                            onSubmitElicitation:
                                ({required String action, String? contentJson}) =>
                                    unawaited(
                                      ctrl.submitElicitation(
                                        entry.step!.index,
                                        action: action,
                                        contentJson: contentJson,
                                        cascadeId: ctrl.activeCascadeId,
                                      ),
                                    ),
                            showProceedArtifact:
                                !ctrl.activeIsRunning &&
                                entry.step!.isArtifact &&
                                entry.step!.requestFeedback &&
                                entryIndex > lastUserEntryIndex,
                            onProceedArtifact: () =>
                                ctrl.approveArtifactFeedback(
                                  artifactUri: entry.step!.fileUri ?? '',
                                  artifactName: entry.step!.text,
                                  cascadeId: ctrl.activeCascadeId,
                                ),
                            onRevertHere:
                                entry.step!.index >= 0 &&
                                    (entry.step!.kind ==
                                            ChatStepKind.userInput ||
                                        entry.step!.kind ==
                                            ChatStepKind.plannerResponse)
                                ? () => confirmRevert(
                                    context,
                                    ctrl,
                                    entry.step!.index,
                                    () => mounted,
                                  )
                                : null,
                            onEditMessage:
                                entry.step!.index >= 0 &&
                                    entry.step!.kind == ChatStepKind.userInput
                                ? () => editPastUserMessage(
                                    context,
                                    ctrl,
                                    entry.step!,
                                    () => mounted,
                                  )
                                : null,
                            feedbackGiven: entry.step!.messageId.isNotEmpty
                                ? ctrl.feedbackForMessage(entry.step!.messageId)
                                : null,
                            onFeedback: entry.step!.messageId.isNotEmpty
                                ? (pos) => ctrl.sendFeedback(
                                    entry.step!.messageId,
                                    positive: pos,
                                  )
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
          child: ScrollToLatestButton(onPressed: _scrollToBottom),
          builder: (context, show, child) =>
              show ? child! : const SizedBox.shrink(),
        ),
              if (contentWidth >= 420 && _chatSearchQuery.isEmpty)
                _buildTurnNavigator(entries),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildTurnNavigator(List<ChatTimelineEntry> entries) {
    return ConversationTurnNavigator(
      turns: _timeline.turnNavItems(
        entries,
        chapters: widget.controller.activeChapters,
      ),
      onSelectTurn: _scrollToEntry,
    );
  }

  static const int _maxTurnJumpIterations = 24;
  static const int _maxPostAlignChecks = 3;

  bool _isTurnNavActive({
    required int navRevision,
    required int selectionRevision,
    required int userScrollRevision,
  }) =>
      mounted &&
      _scrollCtrl.positions.length == 1 &&
      !_scrollCtrl.isThumbDragActive &&
      navRevision == _turnNavigationRevision &&
      selectionRevision == _conversationSelectionRevision &&
      userScrollRevision == _userScrollRevision;

  void _scrollToEntry(String entryId) {
    if (_scrollCtrl.positions.length != 1) return;
    final navRevision = ++_turnNavigationRevision;
    final selectionRevision = _conversationSelectionRevision;
    final userScrollRevision = _userScrollRevision;
    // Jumps are intentionally instantaneous (Duration.zero / jumpTo): in a
    // lazy SliverList.builder, prefix offsets shift as entries mount and
    // measure across frames, so animating would chase a moving target and drift.
    _jumpAndAlignEntry(
      entryId,
      navRevision: navRevision,
      selectionRevision: selectionRevision,
      userScrollRevision: userScrollRevision,
      iterationsLeft: _maxTurnJumpIterations,
    );
  }

  void _jumpAndAlignEntry(
    String entryId, {
    required int navRevision,
    required int selectionRevision,
    required int userScrollRevision,
    required int iterationsLeft,
    double? previousTarget,
    int stableFramesLeft = 1,
    int postAlignChecksLeft = _maxPostAlignChecks,
  }) {
    if (!_isTurnNavActive(
      navRevision: navRevision,
      selectionRevision: selectionRevision,
      userScrollRevision: userScrollRevision,
    )) {
      return;
    }
    final timelineState = _timelineViewKey.currentState;
    if (timelineState == null) return;
    if (timelineState.ensureEntryVisible(
      entryId,
      alignment: 1.0,
      duration: Duration.zero,
    )) {
      if (postAlignChecksLeft > 0) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _jumpAndAlignEntry(
            entryId,
            navRevision: navRevision,
            selectionRevision: selectionRevision,
            userScrollRevision: userScrollRevision,
            iterationsLeft: iterationsLeft,
            postAlignChecksLeft: postAlignChecksLeft - 1,
          );
        });
        WidgetsBinding.instance.ensureVisualUpdate();
      }
      return;
    }

    final offset = timelineState.offsetForEntryId(entryId);
    if (offset == null) return;
    final pos = _scrollCtrl.position;
    final target = offset.clamp(pos.minScrollExtent, pos.maxScrollExtent);
    final moved = pos.pixels != target;
    if (moved) {
      _scrollCtrl.jumpTo(target);
    }
    final targetChanged =
        previousTarget == null || (target - previousTarget).abs() > 0.5;
    final nextStableFramesLeft = moved || targetChanged ? 1 : stableFramesLeft - 1;
    // Allow one extra frame when unchanged so post-frame _ExtentBox height
    // measurements scheduled in the same frame can revise offsetForEntryId.
    if (iterationsLeft <= 0 || (!moved && !targetChanged && stableFramesLeft <= 0)) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _jumpAndAlignEntry(
        entryId,
        navRevision: navRevision,
        selectionRevision: selectionRevision,
        userScrollRevision: userScrollRevision,
        iterationsLeft: iterationsLeft - 1,
        previousTarget: target,
        stableFramesLeft: nextStableFramesLeft,
        postAlignChecksLeft: postAlignChecksLeft,
      );
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  Future<void> _renameActiveConversation(
    AgyController ctrl,
    ConversationSummary item,
  ) async {
    final isCurrent = ctrl.captureConversationContext();
    final editCtrl = TextEditingController(text: item.title);
    final next = await showManagedDialog<String>(
      context: context,
      builder: (dCtx) => AlertDialog(
        title: Text(dCtx.tr('Rename Conversation')),
        content: TextField(
          controller: editCtrl,
          autofocus: true,
          onSubmitted: (v) => Navigator.of(dCtx).pop(v.trim()),
          decoration: agyFieldDecoration(dCtx, hintText: dCtx.tr('Conversation title…')),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dCtx).pop(),
            child: Text(dCtx.tr('Cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dCtx).pop(editCtrl.text.trim()),
            child: Text(dCtx.tr('Save')),
          ),
        ],
      ),
    );
    editCtrl.dispose();
    if (next != null &&
        next.isNotEmpty &&
        next != item.title &&
        mounted &&
        identical(widget.controller, ctrl) &&
        isCurrent()) {
      await ctrl.updateConversationAnnotations(item.cascadeId, title: next);
    }
  }

  List<ChatStep> _turnArtifactsForReply(
    List<ChatStep> steps,
    ChatStep replyStep,
  ) {
    final replyIdx = replyStep.index;
    final replyTextLower = replyStep.text.toLowerCase();
    final seen = <String>{};
    final collected = <ChatStep>[];
    for (var i = steps.length - 1; i >= 0; i--) {
      final s = steps[i];
      if (s.index >= replyIdx) continue;
      if (s.kind == ChatStepKind.userInput) break;
      if (!s.isArtifact || !(s.userFacing || s.isUrlArtifact)) continue;
      final uri = s.fileUri?.trim() ?? '';
      if (uri.isEmpty) continue;
      final key = uri.toLowerCase();
      if (!seen.add(key)) continue;
      final cleanName = s.isUrlArtifact
          ? stripUrlArtifactExtension(s.text)
          : s.text;
      // Match `ref_ui/main.js` `Xud`: skip artifacts already linked in the reply.
      if (replyTextLower.contains(key) ||
          (cleanName.isNotEmpty &&
              replyTextLower.contains('](${cleanName.toLowerCase()})'))) {
        continue;
      }
      collected.add(s);
    }
    return collected.reversed.toList();
  }

  Widget? _buildTurnFooter(
    BuildContext context,
    AgyController ctrl, {
    required List<ChatStep> steps,
    required ChatStep step,
    required int stepIndex,
    required TurnChanges? turnChanges,
    required bool showRunningTasks,
    required int runningTaskCount,
    int activeGoalCount = 0,
    required ValueChanged<String> onOpenArtifact,
  }) {
    final hasFiles = turnChanges != null && turnChanges.files > 0;
    final hasLiveStatus =
        showRunningTasks && (runningTaskCount > 0 || activeGoalCount > 0);
    final turnArtifacts = _turnArtifactsForReply(steps, step);
    final hasArtifacts = turnArtifacts.isNotEmpty;
    if (!hasFiles && !hasLiveStatus && !hasArtifacts) return null;
    final parts = <Widget>[
      if (hasArtifacts)
        _buildTurnArtifactCards(context, turnArtifacts, onOpenArtifact),
      if (hasFiles)
        _buildTurnFilesChangedCard(
          stepIndex: stepIndex,
          turnChanges: turnChanges,
        ),
      if (hasLiveStatus)
        _buildInlineRunningTaskLink(
          context,
          ctrl,
          runningTaskCount: runningTaskCount,
          activeGoalCount: activeGoalCount,
        ),
    ];
    if (parts.length == 1) return parts.single;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < parts.length; i++) ...[
          if (i > 0) const SizedBox(height: 6),
          parts[i],
        ],
      ],
    );
  }

  Widget _buildTurnArtifactCards(
    BuildContext context,
    List<ChatStep> artifacts,
    ValueChanged<String> onOpenArtifact,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return Wrap(
      key: const ValueKey('turn_artifact_cards'),
      spacing: 6,
      runSpacing: 6,
      children: [
        for (final art in artifacts)
          Material(
            color: scheme.surfaceContainerLow,
            shape: RoundedRectangleBorder(
              borderRadius: ExpressiveShape.radius(ExpressiveShape.small),
              side: BorderSide(
                color: scheme.outlineVariant.withValues(alpha: 0.45),
              ),
            ),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: () => onOpenArtifact(art.fileUri!),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 6,
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      art.isUrlArtifact
                          ? Symbols.link_rounded
                          : Symbols.description_rounded,
                      size: 15,
                      color: scheme.primary,
                    ),
                    const SizedBox(width: 6),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 240),
                      child: Text(
                        art.isUrlArtifact
                            ? stripUrlArtifactExtension(art.text)
                            : art.text,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.labelMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    Icon(
                      Symbols.open_in_new_rounded,
                      size: 13,
                      color: scheme.onSurfaceVariant,
                    ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }

  String _formatRunningTasksLabel(BuildContext context, int count) => context.tr(
    count == 1 ? '{0} task running' : '{0} tasks running',
    [count],
  );

  String _formatActiveGoalsLabel(BuildContext context, int count) => context.tr(
    count == 1 ? '{0} active goal' : '{0} active goals',
    [count],
  );

  Widget _buildInlineRunningTaskLink(
    BuildContext context,
    AgyController ctrl, {
    required int runningTaskCount,
    int activeGoalCount = 0,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final hasTasks = runningTaskCount > 0;
    final hasGoals = activeGoalCount > 0;
    final firstTask = hasTasks
        ? ctrl.activeRunningBackgroundTasks.firstOrNull
        : null;

    void openTasks() {
      final taskId = firstTask?.id;
      final openTask = _page.onOpenBackgroundTask;
      if (openTask != null) {
        openTask(taskId);
      } else {
        _page.onOpenInspectorTab(InspectorTab.backgroundTasks);
      }
    }

    void openGoals() => _page.onOpenInspectorTab(InspectorTab.overview);

    // Combined Antigravity 2.0 status line: `1 task running, 1 active goal`.
    if (hasTasks && hasGoals) {
      final taskLabel = _formatRunningTasksLabel(context, runningTaskCount);
      final goalLabel = _formatActiveGoalsLabel(context, activeGoalCount);
      return Align(
        alignment: AlignmentDirectional.centerStart,
        child: Material(
          color: scheme.secondaryContainer.withValues(alpha: 0.45),
          shape: StadiumBorder(
            side: BorderSide(color: scheme.primary.withValues(alpha: 0.25)),
          ),
          clipBehavior: Clip.antiAlias,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                AgyFourDotSpinner(
                  key: const ValueKey('inline_running_tasks_spinner'),
                  size: 14,
                  color: scheme.primary,
                ),
                const SizedBox(width: 7),
                InkWell(
                  key: const ValueKey('inline_running_tasks_link'),
                  borderRadius: BorderRadius.circular(6),
                  onTap: openTasks,
                  child: Text(
                    taskLabel,
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: scheme.onSecondaryContainer,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                Text(
                  ', ',
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                InkWell(
                  key: const ValueKey('inline_active_goals_link'),
                  borderRadius: BorderRadius.circular(6),
                  onTap: openGoals,
                  child: Text(
                    goalLabel,
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: scheme.onSurfaceVariant,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    if (hasGoals) {
      final goalLabel = _formatActiveGoalsLabel(context, activeGoalCount);
      final firstGoalTitle = ctrl.activeGoals
          .where((g) => g.isActive)
          .firstOrNull
          ?.title
          .trim() ??
          '';
      final showGoalPreview =
          firstGoalTitle.isNotEmpty &&
          firstGoalTitle.toLowerCase() != 'goal' &&
          firstGoalTitle != goalLabel;
      return Align(
        alignment: AlignmentDirectional.centerStart,
        child: Material(
          color: scheme.secondaryContainer.withValues(alpha: 0.45),
          shape: StadiumBorder(
            side: BorderSide(color: scheme.primary.withValues(alpha: 0.25)),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            key: const ValueKey('inline_active_goals_link'),
            onTap: openGoals,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Symbols.flag_rounded,
                    size: 14,
                    color: scheme.primary,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    goalLabel,
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: scheme.onSecondaryContainer,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  if (showGoalPreview) ...[
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      child: Text(
                        '·',
                        style: theme.textTheme.labelMedium?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                    Flexible(
                      child: Text(
                        firstGoalTitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(width: 4),
                  Icon(
                    Symbols.chevron_right_rounded,
                    size: 15,
                    color: scheme.onSurfaceVariant,
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    final label = _formatRunningTasksLabel(context, runningTaskCount);
    final taskPreview = firstTask?.displayTitle.trim() ?? '';
    final showPreview = taskPreview.isNotEmpty && taskPreview != label;

    return Align(
      alignment: AlignmentDirectional.centerStart,
      child: Material(
        color: scheme.secondaryContainer.withValues(alpha: 0.50),
        shape: StadiumBorder(
          side: BorderSide(color: scheme.primary.withValues(alpha: 0.28)),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: const ValueKey('inline_running_tasks_link'),
          onTap: openTasks,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                AgyFourDotSpinner(
                  key: const ValueKey('inline_running_tasks_spinner'),
                  size: 14,
                  color: scheme.primary,
                ),
                const SizedBox(width: 7),
                Text(
                  label,
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: scheme.onSecondaryContainer,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (showPreview) ...[
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    child: Text(
                      '·',
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  Flexible(
                    child: Text(
                      taskPreview,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
                const SizedBox(width: 4),
                Icon(
                  Symbols.chevron_right_rounded,
                  size: 15,
                  color: scheme.onSurfaceVariant,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildTurnFilesChangedCard({
    required int stepIndex,
    required TurnChanges turnChanges,
  }) {
    final expanded = _expandedTurnChangeSteps.contains(stepIndex);
    return TurnFilesChangedCard(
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
}

/// Lazily loads and caches the float32 TPDF-dithered GLSL fragment shader for
/// the ambient chat backdrop so 8-bit desktop displays show zero color banding.
class _AmbientBackdropShaderCache {
  static const String assetPath = 'shaders/ambient_backdrop.frag';

  static ui.FragmentProgram? _program;
  static Future<ui.FragmentProgram?>? _pending;

  static ui.FragmentProgram? get current => _program;

  static Future<ui.FragmentProgram?> ensureLoaded() async {
    if (_program != null) return _program;
    if (Platform.environment.containsKey('FLUTTER_TEST')) return null;
    final inFlight = _pending;
    if (inFlight != null) return inFlight;

    final future = () async {
      try {
        final loaded = await ui.FragmentProgram.fromAsset(assetPath);
        _program = loaded;
        return loaded;
      } catch (e, st) {
        reportCaughtError('AMBIENT_SHADER', e, st, 'DEBUG');
        return null;
      }
    }();
    _pending = future;
    return future;
  }
}

class _ChatAmbientBackdrop extends StatefulWidget {
  const _ChatAmbientBackdrop({
    required this.brightness,
    required this.surface,
    required this.primary,
    required this.tertiary,
    required this.isEmptyDraft,
  });

  final Brightness brightness;
  final Color surface;
  final Color primary;
  final Color tertiary;
  final bool isEmptyDraft;

  @override
  State<_ChatAmbientBackdrop> createState() => _ChatAmbientBackdropState();
}

class _ChatAmbientBackdropState extends State<_ChatAmbientBackdrop> {
  ui.FragmentProgram? _program;
  ui.FragmentShader? _shader;
  ui.Image? _bakedImage;
  Object? _bakedKey;
  Object? _bakingKey;
  int _bakeGeneration = 0;

  void _initShader(ui.FragmentProgram? program) {
    if (identical(_program, program)) return;
    _shader?.dispose();
    _program = program;
    _shader = program?.fragmentShader();
  }

  void _scheduleBake(Size logicalSize, double dpr) {
    final shader = _shader;
    if (shader == null || logicalSize.isEmpty) return;
    final pw = (logicalSize.width * dpr).round().clamp(1, 4096);
    final ph = (logicalSize.height * dpr).round().clamp(1, 4096);
    final key = (
      pw,
      ph,
      widget.brightness,
      widget.surface,
      widget.primary,
      widget.tertiary,
      widget.isEmptyDraft,
    );
    if (_bakedKey == key || _bakingKey == key) return;
    _bakingKey = key;
    final gen = ++_bakeGeneration;

    final isDark = widget.brightness == Brightness.dark;
    final topMix = isDark
        ? (widget.isEmptyDraft ? 0.055 : 0.03)
        : (widget.isEmptyDraft ? 0.045 : 0.025);
    final bottomMix = isDark
        ? (widget.isEmptyDraft ? 0.035 : 0.02)
        : (widget.isEmptyDraft ? 0.03 : 0.018);
    final glowAlpha = widget.isEmptyDraft ? (isDark ? 0.055 : 0.045) : 0.0;

    final w = pw.toDouble();
    final h = ph.toDouble();
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder, Rect.fromLTWH(0, 0, w, h));
    _ChatAmbientBackdropPainter.writeShaderUniforms(
      shader,
      width: w,
      height: h,
      surface: widget.surface,
      primary: widget.primary,
      tertiary: widget.tertiary,
      topMix: topMix,
      bottomMix: bottomMix,
      glowAlpha: glowAlpha,
    );
    canvas.drawRect(Rect.fromLTWH(0, 0, w, h), Paint()..shader = shader);
    final picture = recorder.endRecording();
    unawaited(
      picture
          .toImage(pw, ph)
          .then(
            (img) {
              picture.dispose();
              if (!mounted || gen != _bakeGeneration) {
                img.dispose();
                return;
              }
              final prev = _bakedImage;
              setState(() {
                _bakedImage = img;
                _bakedKey = key;
                _bakingKey = null;
              });
              if (prev != null) {
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  prev.dispose();
                });
              }
            },
            onError: (_) {
              picture.dispose();
              if (gen == _bakeGeneration) _bakingKey = null;
            },
          ),
    );
  }

  @override
  void initState() {
    super.initState();
    _initShader(_AmbientBackdropShaderCache.current);
    if (_program == null) {
      unawaited(
        _AmbientBackdropShaderCache.ensureLoaded().then((loaded) {
          if (mounted && loaded != null && !identical(_program, loaded)) {
            setState(() => _initShader(loaded));
          }
        }),
      );
    }
  }

  @override
  void dispose() {
    _bakeGeneration++;
    final img = _bakedImage;
    _bakedImage = null;
    if (img != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => img.dispose());
    }
    _shader?.dispose();
    _shader = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final dpr = MediaQuery.devicePixelRatioOf(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = constraints.biggest;
        if (_shader != null && size.isFinite && !size.isEmpty) {
          _scheduleBake(size, dpr);
        }
        return CustomPaint(
          key: const ValueKey('chat_ambient_backdrop'),
          painter: _ChatAmbientBackdropPainter(
            brightness: widget.brightness,
            surface: widget.surface,
            primary: widget.primary,
            tertiary: widget.tertiary,
            isEmptyDraft: widget.isEmptyDraft,
            shader: _shader,
            bakedImage: _bakedImage,
          ),
        );
      },
    );
  }
}

/// Soft semantic Material 3 tonal gradient backdrop for the main conversation
/// canvas rendered in float32 with pre-quantization TPDF dithering (GLSL
/// `shaders/ambient_backdrop.frag`) to prevent 8-bit color banding on desktop.
/// The shader output is baked once into a cached GPU `ui.Image` per size/theme
/// so scrolling Review or animating side panels blits a single texture instead
/// of re-running a full-screen fragment shader at 180Hz.
class _ChatAmbientBackdropPainter extends CustomPainter {
  const _ChatAmbientBackdropPainter({
    required this.brightness,
    required this.surface,
    required this.primary,
    required this.tertiary,
    required this.isEmptyDraft,
    this.shader,
    this.bakedImage,
  });

  final Brightness brightness;
  final Color surface;
  final Color primary;
  final Color tertiary;
  final bool isEmptyDraft;
  final ui.FragmentShader? shader;
  final ui.Image? bakedImage;

  static void writeShaderUniforms(
    ui.FragmentShader s, {
    required double width,
    required double height,
    required Color surface,
    required Color primary,
    required Color tertiary,
    required double topMix,
    required double bottomMix,
    required double glowAlpha,
  }) {
    var i = 0;
    s.setFloat(i++, width);
    s.setFloat(i++, height);
    s.setFloat(i++, surface.r);
    s.setFloat(i++, surface.g);
    s.setFloat(i++, surface.b);
    s.setFloat(i++, 1.0);
    s.setFloat(i++, primary.r);
    s.setFloat(i++, primary.g);
    s.setFloat(i++, primary.b);
    s.setFloat(i++, 1.0);
    s.setFloat(i++, tertiary.r);
    s.setFloat(i++, tertiary.g);
    s.setFloat(i++, tertiary.b);
    s.setFloat(i++, 1.0);
    s.setFloat(i++, topMix);
    s.setFloat(i++, bottomMix);
    s.setFloat(i++, glowAlpha);
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final rect = Offset.zero & size;
    final img = bakedImage;
    if (img != null) {
      final src = Rect.fromLTWH(
        0,
        0,
        img.width.toDouble(),
        img.height.toDouble(),
      );
      canvas.drawImageRect(
        img,
        src,
        rect,
        Paint()..filterQuality = FilterQuality.low,
      );
      return;
    }

    final isDark = brightness == Brightness.dark;
    final topMix = isDark
        ? (isEmptyDraft ? 0.055 : 0.03)
        : (isEmptyDraft ? 0.045 : 0.025);
    final bottomMix = isDark
        ? (isEmptyDraft ? 0.035 : 0.02)
        : (isEmptyDraft ? 0.03 : 0.018);
    final glowAlpha = isEmptyDraft ? (isDark ? 0.055 : 0.045) : 0.0;

    final s = shader;
    if (s != null) {
      writeShaderUniforms(
        s,
        width: size.width,
        height: size.height,
        surface: surface,
        primary: primary,
        tertiary: tertiary,
        topMix: topMix,
        bottomMix: bottomMix,
        glowAlpha: glowAlpha,
      );
      canvas.drawRect(rect, Paint()..shader = s);
      return;
    }

    // Fallback while shader loads (or inside FLUTTER_TEST).
    final topColor = Color.lerp(surface, primary, topMix)!;
    final bottomColor = Color.lerp(surface, tertiary, bottomMix)!;
    final linearPaint = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [topColor, surface, bottomColor],
        stops: const [0.0, 0.54, 1.0],
      ).createShader(rect);
    canvas.drawRect(rect, linearPaint);
  }

  @override
  bool shouldRepaint(covariant _ChatAmbientBackdropPainter oldDelegate) =>
      !identical(oldDelegate.bakedImage, bakedImage) ||
      oldDelegate.brightness != brightness ||
      oldDelegate.surface != surface ||
      oldDelegate.primary != primary ||
      oldDelegate.tertiary != tertiary ||
      oldDelegate.isEmptyDraft != isEmptyDraft ||
      !identical(oldDelegate.shader, shader);
}
