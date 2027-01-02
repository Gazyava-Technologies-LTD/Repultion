import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/models.dart';
import '../../../l10n/strings.dart';
import '../../design/design.dart';
import '../../theme.dart' show kCodeFontFamily;
import '../../widgets/ansi_terminal_view.dart' show parseAnsiToTextSpans;

/// Resolves the active background task consistently across both the inspector
/// header pill and the output body: explicit selection wins, otherwise the
/// first running task, otherwise the first recorded task.
BackgroundTaskItem? resolveSelectedBackgroundTask(
  List<BackgroundTaskItem> tasks,
  String? selectedTaskId,
) {
  if (tasks.isEmpty) return null;
  if (selectedTaskId != null && selectedTaskId.isNotEmpty) {
    for (final t in tasks) {
      if (t.id == selectedTaskId) return t;
    }
  }
  for (final t in tasks) {
    if (t.isRunning) return t;
  }
  return tasks.first;
}

/// Side-panel viewer matching Antigravity 2.0's `Background Task Output`
/// view: command header, numbered monospace log output, and a collapsible
/// right-hand `Background Tasks` list.
class InspectorBackgroundTasksTab extends StatefulWidget {
  const InspectorBackgroundTasksTab({
    super.key,
    required this.controller,
    this.focusedTaskId,
    this.onTaskSelected,
  });

  final AgyController controller;
  final String? focusedTaskId;
  final ValueChanged<String>? onTaskSelected;

  @override
  State<InspectorBackgroundTasksTab> createState() =>
      _InspectorBackgroundTasksTabState();
}

class _InspectorBackgroundTasksTabState
    extends State<InspectorBackgroundTasksTab> {
  static const double _kTaskListWidth = 248.0;
  static const double _kWideBreakpoint = 520.0;

  final ScrollController _scrollCtrl = SmoothScrollController();
  Timer? _pollTimer;
  Timer? _copiedCmdTimer;
  String? _manualSelectedTaskId;
  String? _activeTaskId;
  String _output = '';
  bool _loading = false;
  bool _showTaskList = false;
  bool _copiedCommand = false;
  bool _showJumpToBottom = false;
  String? _stoppingTaskId;
  bool _stoppingAllTasks = false;
  int _readSeq = 0;
  (AgyController, int, String?, String?)? _activeScope;
  (AgyController, int, String?, String)? _inFlightKey;
  bool _pendingFinalRead = false;
  bool _selectedWasRunning = false;
  (String, double, Brightness, Color)? _parsedLogKey;
  List<List<TextSpan>> _parsedLogLines = const [];

  (AgyController, int, String?, String?) _scopeForTaskId(String? taskId) => (
    widget.controller,
    widget.controller.serverContext,
    widget.controller.activeCascadeId,
    taskId,
  );

  (AgyController, int, String?, String) _inFlightKeyFor(String taskId) => (
    widget.controller,
    widget.controller.serverContext,
    widget.controller.activeCascadeId,
    taskId,
  );

  @override
  void initState() {
    super.initState();
    _manualSelectedTaskId = widget.focusedTaskId;
    _scrollCtrl.addListener(_onScroll);
    widget.controller.conversationChanges.addListener(_onConversationChanged);
    widget.controller.serverChanges.addListener(_onConversationChanged);
    if (widget.controller.serverStatus.isRunning) {
      unawaited(widget.controller.refreshBackgroundTasks());
    }
    _syncSelectionAndPoll();
  }

  @override
  void didUpdateWidget(covariant InspectorBackgroundTasksTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.conversationChanges.removeListener(
        _onConversationChanged,
      );
      oldWidget.controller.serverChanges.removeListener(_onConversationChanged);
      widget.controller.conversationChanges.addListener(_onConversationChanged);
      widget.controller.serverChanges.addListener(_onConversationChanged);
      _manualSelectedTaskId = widget.focusedTaskId;
      _resetOutputForScopeChange();
      _syncSelectionAndPoll();
      return;
    }
    if (widget.focusedTaskId != oldWidget.focusedTaskId) {
      _manualSelectedTaskId = widget.focusedTaskId;
      final nextSelected = _resolveSelected(
        widget.controller.activeBackgroundTasks,
      );
      if (nextSelected?.id != _activeTaskId) {
        _resetOutputForScopeChange();
        _syncSelectionAndPoll();
      }
    }
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _pollTimer = null;
    _copiedCmdTimer?.cancel();
    _copiedCmdTimer = null;
    widget.controller.conversationChanges.removeListener(_onConversationChanged);
    widget.controller.serverChanges.removeListener(_onConversationChanged);
    _scrollCtrl.removeListener(_onScroll);
    _scrollCtrl.dispose();
    super.dispose();
  }

  void _resetOutputForScopeChange() {
    _readSeq++;
    _inFlightKey = null;
    _pendingFinalRead = false;
    _selectedWasRunning = false;
    _output = '';
    _loading = false;
    _showJumpToBottom = false;
  }

  void _onScroll() {
    if (!_scrollCtrl.hasClients) return;
    final pos = _scrollCtrl.position;
    final nearBottom = (pos.maxScrollExtent - pos.pixels) < 64;
    if (_showJumpToBottom == nearBottom && mounted) {
      setState(() => _showJumpToBottom = !nearBottom);
    }
  }

  void _onConversationChanged() {
    if (!mounted) return;
    final prevScope = _activeScope;
    final conversationChanged =
        prevScope == null ||
        prevScope.$1 != widget.controller ||
        prevScope.$2 != widget.controller.serverContext ||
        prevScope.$3 != widget.controller.activeCascadeId;
    if (conversationChanged) {
      _manualSelectedTaskId = widget.focusedTaskId;
    }
    final selected = _resolveSelected(widget.controller.activeBackgroundTasks);
    final nextScope = _scopeForTaskId(selected?.id);
    if (nextScope != prevScope) {
      setState(() {
        _activeTaskId = selected?.id;
        _activeScope = nextScope;
        _resetOutputForScopeChange();
        _selectedWasRunning = selected?.isRunning ?? false;
      });
      _configurePollTimer(selected);
      if (selected != null) {
        unawaited(_fetchOutput(selected));
      }
      return;
    }

    final transitionedToDone =
        _selectedWasRunning && selected != null && !selected.isRunning;
    _selectedWasRunning = selected?.isRunning ?? false;
    setState(() {});
    _configurePollTimer(selected);
    if (transitionedToDone) {
      _triggerFinalTailRead(selected);
    }
  }

  void _triggerFinalTailRead(BackgroundTaskItem task) {
    final key = _inFlightKeyFor(task.id);
    if (_inFlightKey == key) {
      _pendingFinalRead = true;
      return;
    }
    unawaited(_fetchOutput(task, silent: true));
  }

  BackgroundTaskItem? _resolveSelected(List<BackgroundTaskItem> tasks) =>
      resolveSelectedBackgroundTask(tasks, _manualSelectedTaskId);

  void _syncSelectionAndPoll() {
    final tasks = widget.controller.activeBackgroundTasks;
    final selected = _resolveSelected(tasks);
    _activeTaskId = selected?.id;
    _activeScope = _scopeForTaskId(selected?.id);
    _selectedWasRunning = selected?.isRunning ?? false;
    _configurePollTimer(selected);
    if (selected != null) {
      unawaited(_fetchOutput(selected));
    }
  }

  void _configurePollTimer(BackgroundTaskItem? selected) {
    final shouldPoll = selected != null && selected.isRunning;
    if (!shouldPoll) {
      _pollTimer?.cancel();
      _pollTimer = null;
      return;
    }
    _pollTimer ??= Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) {
        _pollTimer?.cancel();
        _pollTimer = null;
        return;
      }
      final current = _resolveSelected(widget.controller.activeBackgroundTasks);
      if (current == null) {
        _pollTimer?.cancel();
        _pollTimer = null;
        return;
      }
      if (!current.isRunning) {
        _pollTimer?.cancel();
        _pollTimer = null;
        if (_selectedWasRunning) {
          _selectedWasRunning = false;
          _triggerFinalTailRead(current);
        }
        return;
      }
      unawaited(_fetchOutput(current, silent: true));
    });
  }

  Future<void> _fetchOutput(
    BackgroundTaskItem task, {
    bool silent = false,
  }) async {
    final key = _inFlightKeyFor(task.id);
    if (_inFlightKey == key) {
      return;
    }
    final seq = ++_readSeq;
    _inFlightKey = key;
    final wasNearBottom =
        !_scrollCtrl.hasClients ||
        (_scrollCtrl.position.maxScrollExtent - _scrollCtrl.position.pixels) <
            64;
    if (!silent && mounted) {
      setState(() => _loading = true);
    }
    try {
      final next = await widget.controller.readBackgroundTaskOutput(task);
      if (!mounted || seq != _readSeq || _scopeForTaskId(_activeTaskId) != (
        key.$1,
        key.$2,
        key.$3,
        key.$4,
      )) {
        return;
      }
      setState(() {
        _output = next;
        _loading = false;
      });
      if (wasNearBottom && _scrollCtrl.hasClients) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || !_scrollCtrl.hasClients) return;
          _scrollCtrl.jumpTo(_scrollCtrl.position.maxScrollExtent);
        });
      }
    } finally {
      if (_readSeq == seq && _inFlightKey == key) {
        _inFlightKey = null;
        if (_pendingFinalRead && mounted) {
          _pendingFinalRead = false;
          final current = _resolveSelected(
            widget.controller.activeBackgroundTasks,
          );
          if (current != null &&
              _inFlightKeyFor(current.id) == key &&
              _scopeForTaskId(_activeTaskId) ==
                  (key.$1, key.$2, key.$3, key.$4)) {
            unawaited(_fetchOutput(current, silent: true));
          }
        }
      }
    }
  }

  void _selectTask(BackgroundTaskItem task, {required bool closeSidebar}) {
    if (_manualSelectedTaskId == task.id && _activeTaskId == task.id) {
      if (closeSidebar && _showTaskList) {
        setState(() => _showTaskList = false);
      }
      return;
    }
    final taskChanged = _activeTaskId != task.id;
    setState(() {
      _manualSelectedTaskId = task.id;
      _activeTaskId = task.id;
      _activeScope = _scopeForTaskId(task.id);
      if (taskChanged) {
        _resetOutputForScopeChange();
      }
      _selectedWasRunning = task.isRunning;
      if (closeSidebar) _showTaskList = false;
    });
    widget.onTaskSelected?.call(task.id);
    _configurePollTimer(task);
    if (taskChanged) {
      unawaited(_fetchOutput(task));
    }
  }

  Future<void> _copyCommand(String command) async {
    await Clipboard.setData(ClipboardData(text: command));
    if (!mounted) return;
    _copiedCmdTimer?.cancel();
    setState(() => _copiedCommand = true);
    _copiedCmdTimer = Timer(const Duration(milliseconds: 1600), () {
      if (mounted) setState(() => _copiedCommand = false);
    });
  }

  void _scrollToBottom() {
    if (!_scrollCtrl.hasClients) return;
    _scrollCtrl.animateTo(
      _scrollCtrl.position.maxScrollExtent,
      duration: MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : ExpressiveMotion.durationFast,
      curve: ExpressiveMotion.emphasizedDecelerate,
    );
  }

  List<List<TextSpan>> _ansiLinesFor(
    String raw, {
    required TextStyle lineStyle,
    required Brightness brightness,
    required Color surface,
  }) {
    if (raw.isEmpty) return const [];
    final key = (raw, lineStyle.fontSize ?? 12.0, brightness, surface);
    if (_parsedLogKey == key) return _parsedLogLines;
    final flat = parseAnsiToTextSpans(
      raw,
      baseStyle: lineStyle,
      isDark: brightness == Brightness.dark,
      terminalBackground: surface,
      maxColumn: null,
    );
    final out = <List<TextSpan>>[<TextSpan>[]];
    for (final span in flat) {
      final text = span.text ?? '';
      if (text.isEmpty) continue;
      final parts = text.split('\n');
      for (var i = 0; i < parts.length; i++) {
        if (i > 0) out.add(<TextSpan>[]);
        if (parts[i].isNotEmpty) {
          out.last.add(TextSpan(text: parts[i], style: span.style));
        }
      }
    }
    _parsedLogKey = key;
    _parsedLogLines = out;
    return out;
  }

  Future<void> _stopTask(BackgroundTaskItem task) async {
    if (_stoppingTaskId == task.id) return;
    setState(() => _stoppingTaskId = task.id);
    try {
      final ok = await widget.controller.stopBackgroundTask(task);
      if (!ok && mounted) {
        final msg = widget.controller.lastError?.trim() ?? '';
        if (msg.isNotEmpty) {
          widget.controller.setInAppNotice(msg);
        }
      }
    } finally {
      if (mounted && _stoppingTaskId == task.id) {
        setState(() => _stoppingTaskId = null);
      }
    }
  }

  Future<void> _stopAllTasks() async {
    if (_stoppingAllTasks) return;
    setState(() => _stoppingAllTasks = true);
    try {
      final ok = await widget.controller.stopAllBackgroundTasks();
      if (!ok && mounted) {
        final msg = widget.controller.lastError?.trim() ?? '';
        if (msg.isNotEmpty) {
          widget.controller.setInAppNotice(msg);
        }
      }
    } finally {
      if (mounted) {
        setState(() => _stoppingAllTasks = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final tasks = widget.controller.activeBackgroundTasks;
    final selected = _resolveSelected(tasks);
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final dividerColor = scheme.outlineVariant.withValues(alpha: 0.28);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.fromLTRB(14, 4, 6, 4),
          decoration: BoxDecoration(
            color: scheme.surface,
            border: Border(
              top: BorderSide(color: dividerColor),
              bottom: BorderSide(color: dividerColor),
            ),
          ),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  context.tr('Background Task Output'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: textTheme.labelLarge?.copyWith(
                    color: scheme.onSurface,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
              if (tasks.isNotEmpty)
                IconButton(
                  tooltip: context.tr('Toggle sidebar'),
                  visualDensity: VisualDensity.compact,
                  iconSize: 17,
                  style: _showTaskList
                      ? IconButton.styleFrom(
                          backgroundColor: scheme.surfaceContainerHigh,
                        )
                      : null,
                  onPressed: () =>
                      setState(() => _showTaskList = !_showTaskList),
                  icon: Icon(
                    Symbols.format_list_bulleted_rounded,
                    color: _showTaskList
                        ? scheme.onSurface
                        : scheme.onSurfaceVariant,
                  ),
                ),
            ],
          ),
        ),
        Expanded(
          child: LayoutBuilder(
            builder: (context, constraints) {
              final isWide = constraints.maxWidth >= _kWideBreakpoint;
              final outputPane = _buildOutputPane(context, selected);
              final listPane = _buildTaskListPane(
                context,
                tasks,
                selected,
                closeOnSelect: !isWide,
              );

              if (isWide) {
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(child: outputPane),
                    if (_showTaskList) ...[
                      VerticalDivider(
                        width: 1,
                        thickness: 1,
                        color: dividerColor,
                      ),
                      SizedBox(
                        width: _kTaskListWidth,
                        child: ColoredBox(
                          color: scheme.surface,
                          child: listPane,
                        ),
                      ),
                    ],
                  ],
                );
              }

              final drawerWidth = _kTaskListWidth.clamp(
                180.0,
                (constraints.maxWidth * 0.85).clamp(180.0, _kTaskListWidth),
              );

              return Stack(
                children: [
                  Positioned.fill(child: outputPane),
                  if (_showTaskList) ...[
                    Positioned.fill(
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () => setState(() => _showTaskList = false),
                        child: ColoredBox(
                          color: Colors.black.withValues(
                            alpha: isDark ? 0.28 : 0.10,
                          ),
                        ),
                      ),
                    ),
                    Positioned(
                      top: 0,
                      bottom: 0,
                      right: 0,
                      width: drawerWidth,
                      child: Material(
                        color: scheme.surfaceContainerLow,
                        elevation: 6,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.horizontal(
                            left: Radius.circular(ExpressiveShape.large),
                          ),
                          side: BorderSide(
                            color: scheme.outlineVariant.withValues(alpha: 0.4),
                          ),
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: listPane,
                      ),
                    ),
                  ],
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _buildOutputPane(
    BuildContext context,
    BackgroundTaskItem? selected,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final logBg = isDark ? scheme.surfaceContainerLowest : scheme.surface;
    final dividerColor = scheme.outlineVariant.withValues(alpha: 0.28);
    final codeSize = widget.controller.settings.codeFontSize.clamp(11.0, 18.0);

    if (selected == null) {
      return ColoredBox(
        color: logBg,
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Text(
              context.tr('No background tasks recorded yet.'),
              textAlign: TextAlign.center,
              style: textTheme.bodyMedium?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
        ),
      );
    }

    final lineStyle = TextStyle(
      fontFamily: kCodeFontFamily,
      fontSize: codeSize - 0.5,
      height: 1.5,
      color: scheme.onSurface,
    );
    final ansiLines = _ansiLinesFor(
      _output,
      lineStyle: lineStyle,
      brightness: Theme.of(context).brightness,
      surface: logBg,
    );
    final gutterWidth = (ansiLines.length.toString().length * 7.8 + 20.0).clamp(
      36.0,
      74.0,
    );
    final stopping = _stoppingTaskId == selected.id;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.fromLTRB(14, 8, 6, 8),
          decoration: BoxDecoration(
            color: scheme.surface,
            border: Border(bottom: BorderSide(color: dividerColor)),
          ),
          child: Row(
            children: [
              Expanded(
                child: SelectableText(
                  selected.displayCommand,
                  maxLines: 2,
                  style: textTheme.bodySmall?.copyWith(
                    fontFamily: kCodeFontFamily,
                    fontWeight: FontWeight.w500,
                    color: scheme.onSurface,
                  ),
                ),
              ),
              if (selected.isRunning)
                IconButton(
                  tooltip: context.tr('Stop task'),
                  visualDensity: VisualDensity.compact,
                  iconSize: 16,
                  onPressed: stopping
                      ? null
                      : () => unawaited(_stopTask(selected)),
                  icon: stopping
                      ? SizedBox(
                          width: 15,
                          height: 15,
                          child: CircularProgressIndicator(
                            strokeWidth: 1.8,
                            padding: EdgeInsets.zero,
                            color: scheme.error,
                          ),
                        )
                      : Icon(
                          Symbols.stop_circle_rounded,
                          color: scheme.error,
                        ),
                ),
              IconButton(
                tooltip: context.tr('Copy command'),
                visualDensity: VisualDensity.compact,
                iconSize: 16,
                onPressed: () => unawaited(_copyCommand(selected.displayCommand)),
                icon: Icon(
                  _copiedCommand
                      ? Symbols.check_rounded
                      : Symbols.content_copy_rounded,
                  color: _copiedCommand
                      ? scheme.primary
                      : scheme.onSurfaceVariant,
                ),
              ),
              IconButton(
                tooltip: context.tr('Refresh'),
                visualDensity: VisualDensity.compact,
                iconSize: 16,
                onPressed: () => unawaited(_fetchOutput(selected)),
                icon: Icon(
                  Symbols.refresh_rounded,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: ColoredBox(
            color: logBg,
            child: Stack(
              children: [
                if (ansiLines.isEmpty)
                  Center(
                    child: Text(
                      _loading || selected.isRunning
                          ? context.tr('Waiting for output…')
                          : context.tr('Empty log'),
                      style: textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  )
                else
                  SelectionArea(
                    child: ListView.builder(
                      controller: _scrollCtrl,
                      padding: const EdgeInsets.fromLTRB(0, 10, 0, 20),
                      itemCount: ansiLines.length,
                      itemBuilder: (context, index) {
                        final rowSpans = ansiLines[index];
                        return Padding(
                          padding: const EdgeInsets.only(right: 14),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              SizedBox(
                                width: gutterWidth,
                                child: Padding(
                                  padding: const EdgeInsets.only(right: 12),
                                  child: Text(
                                    '${index + 1}',
                                    textAlign: TextAlign.right,
                                    style: TextStyle(
                                      fontFamily: kCodeFontFamily,
                                      fontSize: codeSize - 1,
                                      height: 1.5,
                                      color: scheme.onSurfaceVariant.withValues(
                                        alpha: 0.40,
                                      ),
                                      fontFeatures: const [
                                        FontFeature.tabularFigures(),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                              Expanded(
                                child: Text.rich(
                                  TextSpan(
                                    children: rowSpans.isEmpty
                                        ? const [TextSpan(text: ' ')]
                                        : rowSpans,
                                  ),
                                  style: lineStyle,
                                ),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                  ),
                if (_showJumpToBottom && ansiLines.isNotEmpty)
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 14,
                    child: Center(
                      child: Tooltip(
                        message: context.tr('Jump to bottom'),
                        child: Material(
                          color: scheme.surfaceContainerHigh,
                          elevation: 3,
                          shape: CircleBorder(
                            side: BorderSide(
                              color: scheme.outlineVariant.withValues(
                                alpha: 0.45,
                              ),
                            ),
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: InkWell(
                            onTap: _scrollToBottom,
                            child: SizedBox.square(
                              dimension: 34,
                              child: Icon(
                                Symbols.arrow_downward_rounded,
                                size: 17,
                                color: scheme.onSurface,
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
        ),
      ],
    );
  }

  Widget _buildTaskListPane(
    BuildContext context,
    List<BackgroundTaskItem> tasks,
    BackgroundTaskItem? selected, {
    required bool closeOnSelect,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 10, 6, 8),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  context.tr('Background Tasks'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: textTheme.titleSmall?.copyWith(
                    color: scheme.onSurface,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (tasks.any((t) => t.isRunning))
                IconButton(
                  key: const ValueKey('stop_all_background_tasks_button'),
                  tooltip: context.tr('Stop all tasks'),
                  visualDensity: VisualDensity.compact,
                  iconSize: 16,
                  onPressed: _stoppingAllTasks
                      ? null
                      : () => unawaited(_stopAllTasks()),
                  icon: _stoppingAllTasks
                      ? SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(
                            strokeWidth: 1.8,
                            padding: EdgeInsets.zero,
                            color: scheme.error,
                          ),
                        )
                      : Icon(
                          Symbols.stop_circle_rounded,
                          color: scheme.error,
                        ),
                ),
              IconButton(
                tooltip: context.tr('Hide task list'),
                visualDensity: VisualDensity.compact,
                iconSize: 16,
                onPressed: () => setState(() => _showTaskList = false),
                icon: Icon(
                  Symbols.close_rounded,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
        Divider(
          height: 1,
          color: scheme.outlineVariant.withValues(alpha: 0.25),
        ),
        Expanded(
          child: tasks.isEmpty
              ? Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 10,
                  ),
                  child: Text(
                    context.tr('No background tasks recorded yet.'),
                    style: textTheme.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                )
              : ListView.builder(
                  padding: const EdgeInsets.fromLTRB(8, 8, 8, 10),
                  itemCount: tasks.length,
                  itemBuilder: (context, index) {
                    final task = tasks[index];
                    final isSelected = selected?.id == task.id;
                    final fg = isSelected
                        ? scheme.onSecondaryContainer
                        : scheme.onSurface;
                    final iconColor = task.isFailed
                        ? scheme.error
                        : (task.isRunning
                              ? scheme.primary
                              : (isSelected
                                    ? scheme.onSecondaryContainer
                                    : scheme.onSurfaceVariant));
                    final iconData = task.isTimer
                        ? Symbols.timer_rounded
                        : (task.isFailed
                              ? Symbols.cancel_rounded
                              : Symbols.terminal_rounded);

                    return Padding(
                      padding: const EdgeInsets.only(bottom: 3),
                      child: Material(
                        color: isSelected
                            ? scheme.secondaryContainer
                            : Colors.transparent,
                        borderRadius: ExpressiveShape.radius(
                          ExpressiveShape.medium,
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: InkWell(
                          onTap: () =>
                              _selectTask(task, closeSidebar: closeOnSelect),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 7,
                            ),
                            child: Row(
                              children: [
                                Icon(iconData, size: 15, color: iconColor),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    task.displayTitle,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: textTheme.labelMedium?.copyWith(
                                      color: fg,
                                      fontWeight: isSelected
                                          ? FontWeight.w600
                                          : FontWeight.w400,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }
}
