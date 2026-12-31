import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import '../../l10n/strings.dart';
import '../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/agy_controller.dart';
import '../../core/models.dart';
import '../../core/services/notifications.dart' show formatHomeGreeting;
import '../theme.dart' show agyFieldDecoration;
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

class _ChatPageHostState extends State<ChatPage> {
  // The shell still listens to the shared conversation slice.
  _ChatPageContent? _content;

  @override
  void didUpdateWidget(covariant ChatPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller ||
        oldWidget.sidebarCollapsed != widget.sidebarCollapsed ||
        oldWidget.inspectorOpen != widget.inspectorOpen ||
        oldWidget.inspectorTab != widget.inspectorTab ||
        oldWidget.overviewOpen != widget.overviewOpen) {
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
  (int, double, bool, double)? _cachedLayoutKey;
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

  /// Shared slice listenable for both the timeline and composer slot.
  /// `ChatComposer` reads fields across these slices directly without an outer
  /// `ListenableBuilder` of its own:
  /// - `mainConversationChanges`: `isEmptyDraft`, `showOpenElsewhereBanner`,
  ///   `activeIsRunning`, `activeExecutionStatus`, `activeGenerating`,
  ///   `queuedMessages`, `creatingConversation`.
  /// - `serverChanges`: `selectedModelOption`, `models`, `quotaGroups`,
  ///   `serverStatus`, `authStatus`, remote/cloud status.
  /// - `settingsChanges`: `conversationMaxWidth`, `plannerMode`,
  ///   `effectivePermissionPreset`, `sendKeyMode`, `queuedMessageDelivery`.
  /// - `workspaceChanges` / `sidebarChanges` (when drafting): `draftProject`,
  ///   `visibleProjects`, `vcsState.currentRef`, mention candidates.
  /// - `extensionsChanges`: `mcpServersNeedingAuth`, slash/mention candidates.
  /// `draftChanges` is intentionally excluded so keystrokes only rebuild inside
  /// `ChatComposer`.
  Listenable _chatSlices(AgyController ctrl) {
    final includeSidebar = ctrl.activeCascadeId == null;
    if (!identical(_slicesController, ctrl) ||
        _slicesIncludeSidebar != includeSidebar ||
        _mergedSlices == null) {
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
    }
    return _mergedSlices!;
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
          final layoutKey = (
            layoutBuildToken,
            widthBucket,
            horizontalInset == ExpressiveSpacing.medium,
            constraints.maxHeight,
          );
          if (_cachedLayoutKey == layoutKey && _cachedLayoutChild != null) {
            return _cachedLayoutChild!;
          }
          final maxHeight = constraints.maxHeight;
          final child = Stack(
            fit: StackFit.expand,
            children: [
              Positioned.fill(
                child: RepaintBoundary(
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
              Column(
                children: [
                  Expanded(
                    child: ListenableBuilder(
                      listenable: slices,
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
              if (_page.sidebarCollapsed)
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
                        _page.overviewOpen ||
                        (_page.inspectorOpen &&
                            _page.inspectorTab == InspectorTab.overview),
                    onTap: () => _page.onOpenInspectorTab(InspectorTab.overview),
                  ),
                ),
                const SizedBox(width: 4),
                _topActionPill(
                  context,
                  icon: Symbols.vertical_split_rounded,
                  tooltip: context.tr('Toggle inspector'),
                  active:
                      _page.inspectorOpen &&
                      _page.inspectorTab != InspectorTab.overview,
                  onTap: () => _page.onOpenInspectorTab(
                    _page.inspectorTab == InspectorTab.overview
                        ? InspectorTab.files
                        : _page.inspectorTab,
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

    void openFile(String uri) {
      ctrl.openFile(uri);
      if (!_page.inspectorOpen || _page.inspectorTab != InspectorTab.files) {
        _page.onOpenInspectorTab(InspectorTab.files);
      }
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
    return Stack(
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
                              stepIndex: entry.step!.index,
                              turnChanges: turnChanges,
                              showRunningTasks:
                                  showInlineRunningTaskLink &&
                                  entryIndex == latestFinalResponseEntryIndex,
                              runningTaskCount: bgRunningCount,
                              activeGoalCount: activeGoalCount,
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
    );
  }

  Widget _buildTurnNavigator(List<ChatTimelineEntry> entries) {
    return ConversationTurnNavigator(
      turns: _timeline.turnNavItems(entries),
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

  Widget? _buildTurnFooter(
    BuildContext context,
    AgyController ctrl, {
    required int stepIndex,
    required TurnChanges? turnChanges,
    required bool showRunningTasks,
    required int runningTaskCount,
    int activeGoalCount = 0,
  }) {
    final hasFiles = turnChanges != null && turnChanges.files > 0;
    final hasLiveStatus =
        showRunningTasks && (runningTaskCount > 0 || activeGoalCount > 0);
    if (!hasFiles && !hasLiveStatus) return null;
    final filesCard = hasFiles
        ? _buildTurnFilesChangedCard(
            stepIndex: stepIndex,
            turnChanges: turnChanges,
          )
        : null;
    final runningLink = hasLiveStatus
        ? _buildInlineRunningTaskLink(
            context,
            ctrl,
            runningTaskCount: runningTaskCount,
            activeGoalCount: activeGoalCount,
          )
        : null;
    if (filesCard != null && runningLink != null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          filesCard,
          const SizedBox(height: 6),
          runningLink,
        ],
      );
    }
    return filesCard ?? runningLink;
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

/// Builds a premultiplied-alpha RGBA8888 128×128 Interleaved Gradient Noise
/// tile whose per-pixel delta is strictly bounded to 1/255 (`R,G,B <= A <= 1`).
@visibleForTesting
Uint8List buildAmbientDitherPixels({required bool isDark, int dim = 128}) {
  final pixels = Uint8List(dim * dim * 4);
  for (var y = 0; y < dim; y++) {
    for (var x = 0; x < dim; x++) {
      // Interleaved Gradient Noise (Jimenez 2014) in [0, 1).
      final inner = (0.06711056 * x + 0.00583715 * y) % 1.0;
      final ign = (52.9829189 * inner) % 1.0;
      if (ign > 0.5) {
        final offset = (y * dim + x) * 4;
        if (isDark) {
          // Premultiplied +1/255 lift on dark surfaces (R=G=B=A=1).
          pixels[offset] = 1;
          pixels[offset + 1] = 1;
          pixels[offset + 2] = 1;
          pixels[offset + 3] = 1;
        } else {
          // Premultiplied -1/255 shade on light surfaces (R=G=B=0, A=1).
          pixels[offset + 3] = 1;
        }
      }
    }
  }
  return pixels;
}

/// Lazily creates cached 128×128 premultiplied dither tiles (one per brightness)
/// used to eliminate 8-bit gradient banding on desktop displays.
class _AmbientDitherCache {
  static ui.Image? _darkTile;
  static ui.Image? _lightTile;
  static Future<ui.Image>? _pendingDark;
  static Future<ui.Image>? _pendingLight;

  static ui.Image? current(Brightness brightness) =>
      brightness == Brightness.dark ? _darkTile : _lightTile;

  static Future<ui.Image?> ensureLoaded(Brightness brightness) async {
    final isDark = brightness == Brightness.dark;
    final cached = current(brightness);
    if (cached != null) return cached;
    if (Platform.environment.containsKey('FLUTTER_TEST')) return null;
    final inFlight = isDark ? _pendingDark : _pendingLight;
    if (inFlight != null) return inFlight;

    const dim = 128;
    final pixels = buildAmbientDitherPixels(isDark: isDark, dim: dim);
    final completer = Completer<ui.Image>();
    if (isDark) {
      _pendingDark = completer.future;
    } else {
      _pendingLight = completer.future;
    }
    ui.decodeImageFromPixels(
      pixels,
      dim,
      dim,
      ui.PixelFormat.rgba8888,
      (image) {
        if (isDark) {
          _darkTile = image;
        } else {
          _lightTile = image;
        }
        if (!completer.isCompleted) completer.complete(image);
      },
    );
    return completer.future;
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
  ui.Image? _ditherTile;

  @override
  void initState() {
    super.initState();
    _syncDitherTile();
  }

  @override
  void didUpdateWidget(covariant _ChatAmbientBackdrop oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.brightness != widget.brightness) {
      _syncDitherTile();
    }
  }

  void _syncDitherTile() {
    final brightness = widget.brightness;
    final cached = _AmbientDitherCache.current(brightness);
    _ditherTile = cached;
    if (cached == null) {
      unawaited(
        _AmbientDitherCache.ensureLoaded(brightness).then((img) {
          if (mounted &&
              img != null &&
              widget.brightness == brightness &&
              _ditherTile != img) {
            setState(() => _ditherTile = img);
          }
        }),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      key: const ValueKey('chat_ambient_backdrop'),
      painter: _ChatAmbientBackdropPainter(
        brightness: widget.brightness,
        surface: widget.surface,
        primary: widget.primary,
        tertiary: widget.tertiary,
        isEmptyDraft: widget.isEmptyDraft,
        ditherTile: _ditherTile,
      ),
    );
  }
}

/// Soft semantic Material 3 tonal gradient backdrop for the main conversation
/// canvas with smoothstep stops and ordered blue-noise dithering to prevent
/// 8-bit color banding on Windows/desktop displays.
class _ChatAmbientBackdropPainter extends CustomPainter {
  const _ChatAmbientBackdropPainter({
    required this.brightness,
    required this.surface,
    required this.primary,
    required this.tertiary,
    required this.isEmptyDraft,
    this.ditherTile,
  });

  final Brightness brightness;
  final Color surface;
  final Color primary;
  final Color tertiary;
  final bool isEmptyDraft;
  final ui.Image? ditherTile;

  static final Float64List _identityMatrix = Float64List.fromList(<double>[
    1, 0, 0, 0,
    0, 1, 0, 0,
    0, 0, 1, 0,
    0, 0, 0, 1,
  ]);

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final rect = Offset.zero & size;
    final isDark = brightness == Brightness.dark;

    // 1. Single opaque base wash interpolated directly from surface (avoids
    // compounding quantization across multiple low-alpha passes).
    final topMix = isDark
        ? (isEmptyDraft ? 0.055 : 0.03)
        : (isEmptyDraft ? 0.045 : 0.025);
    final bottomMix = isDark
        ? (isEmptyDraft ? 0.035 : 0.02)
        : (isEmptyDraft ? 0.03 : 0.018);

    final topColor = Color.lerp(surface, primary, topMix)!;
    final midTopColor = Color.lerp(surface, primary, topMix * 0.35)!;
    final midBottomColor = Color.lerp(surface, tertiary, bottomMix * 0.35)!;
    final bottomColor = Color.lerp(surface, tertiary, bottomMix)!;

    final linearPaint = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [
          topColor,
          midTopColor,
          surface,
          midBottomColor,
          bottomColor,
        ],
        stops: const [0.0, 0.28, 0.54, 0.78, 1.0],
      ).createShader(rect);
    canvas.drawRect(rect, linearPaint);

    // 2. Gentle smoothstep upper glow on the empty welcome screen.
    if (isEmptyDraft) {
      final glowAlpha = isDark ? 0.055 : 0.045;
      final glowPaint = Paint()
        ..shader = RadialGradient(
          center: const Alignment(0.0, -0.55),
          radius: 0.92,
          colors: [
            primary.withValues(alpha: glowAlpha),
            primary.withValues(alpha: glowAlpha * 0.72),
            primary.withValues(alpha: glowAlpha * 0.36),
            primary.withValues(alpha: glowAlpha * 0.11),
            primary.withValues(alpha: 0.0),
          ],
          stops: const [0.0, 0.25, 0.52, 0.78, 1.0],
        ).createShader(rect);
      canvas.drawRect(rect, glowPaint);
    }

    // 3. Subtle Interleaved Gradient Noise dither pass breaks up remaining
    // 8-bit quantization steps into an imperceptibly smooth transition.
    final tile = ditherTile;
    if (tile != null) {
      final ditherPaint = Paint()
        ..shader = ui.ImageShader(
          tile,
          TileMode.repeated,
          TileMode.repeated,
          _identityMatrix,
        );
      canvas.drawRect(rect, ditherPaint);
    }
  }

  @override
  bool shouldRepaint(covariant _ChatAmbientBackdropPainter oldDelegate) =>
      oldDelegate.brightness != brightness ||
      oldDelegate.surface != surface ||
      oldDelegate.primary != primary ||
      oldDelegate.tertiary != tertiary ||
      oldDelegate.isEmptyDraft != isEmptyDraft ||
      oldDelegate.ditherTile != ditherTile;
}
