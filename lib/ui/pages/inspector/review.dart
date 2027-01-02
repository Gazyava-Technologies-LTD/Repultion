import 'package:flutter/services.dart';
import '../../../l10n/strings.dart';
import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../../core/agy_controller.dart';
import '../../../core/models.dart';
import '../../theme.dart' show kCodeFontFamily;
import '../../widgets/code_syntax.dart';
import '../../widgets/dialog_lifecycle.dart';
import '../../widgets/file_icon.dart';

import 'diff_store.dart';
import 'navigation.dart';
import 'review_cache.dart';
import 'overview.dart';
import 'images.dart';

class InspectorReviewTab extends StatelessWidget {
  const InspectorReviewTab(this.ctrl, this.state, {super.key});

  final AgyController ctrl;
  final InspectorSession state;

  void _scheduleVisibleDiffs({bool fromScroll = false}) {
    if (state.reviewVisibilityCheckScheduled) return;
    if (fromScroll && !state.diffs.needsVisibilityScheduling()) return;
    state.reviewVisibilityCheckScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      state.reviewVisibilityCheckScheduled = false;
      if (!state.mounted ||
          state.activeTab != InspectorTab.diffs ||
          state.controller.isInTray) {
        return;
      }
      final listState = state.diffs.reviewListKey.currentState;
      if (listState == null) return;
      final list = listState.widget;
      final wanted = listState.visibleExpandedFileUris();
      final selected = state.diffs.selectedDiffUri;
      if (selected != null &&
          list.files.any((file) => file.uri == selected && !file.collapsed)) {
        wanted.add(selected);
      }

      final changed = state.diffs.scheduleVisible(wanted);
      state.diffs.pumpDiffStatsQueue();
      if (changed) state.updatePanel(() {});
    });
    if (!fromScroll) {
      WidgetsBinding.instance.ensureVisualUpdate();
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([
      ctrl.conversationChanges,
      ctrl.workspaceChanges,
      ctrl.settingsChanges,
    ]),
    builder: (context, _) => _buildContent(context),
  );

  Widget _buildContent(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final allDiffs = ctrl.activeDiffs;
    final snapshotsByUri = {for (final d in allDiffs) d.uri: snapshotOf(d)};
    state.diffs.acceptedDiffsByUri.removeWhere((uri, snapshot) {
      if (snapshotsByUri[uri] == snapshot) return false;
      state.diffs.collapsedDiffUris.remove(uri);
      return true;
    });

    if (allDiffs.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            context.tr('No file diffs in the active conversation yet.'),
            textAlign: TextAlign.center,
            style: textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        ),
      );
    }

    final turns = state.collectReviewTurns(ctrl);
    final selectedTurn = state.diffs.selectedTurnStepIndex == null
        ? null
        : turns
              .where((t) => t.stepIndex == state.diffs.selectedTurnStepIndex)
              .firstOrNull;
    final serverTurnDiffs = state.diffs.selectedTurnStepIndex == null
        ? null
        : state.diffs.serverTurnDiffsByStep[state.diffs.selectedTurnStepIndex!];
    final diffs = state.diffs.selectedTurnStepIndex == null
        ? allDiffs
        : (serverTurnDiffs != null && serverTurnDiffs.isNotEmpty)
        ? serverTurnDiffs
        : allDiffs
              .where(
                (d) =>
                    selectedTurn?.fileUris.contains(
                      reviewPathKey(fileUriToPath(d.uri)),
                    ) ??
                    false,
              )
              .toList();

    final activeUri = diffs.any((d) => d.uri == state.diffs.selectedDiffUri)
        ? state.diffs.selectedDiffUri!
        : diffs.firstOrNull?.uri;
    final allCollapsed = diffs.every(
      (d) => state.diffs.collapsedDiffUris.contains(d.uri),
    );

    var reviewTotalsPartial = false;
    final cachedDiffs = List<ComputedDiff?>.filled(diffs.length, null);
    final reviewFiles = List<ReviewDiffFile>.generate(diffs.length, (i) {
      final d = diffs[i];
      final fsPath = fileUriToPath(d.uri);
      final relDir = state.relativeDirFor(d.uri, ctrl);
      final isImg =
          AgyController.classifyFilePreviewKind(fsPath) ==
          FilePreviewKind.image;
      if (isImg) {
        final collapsed = state.diffs.collapsedDiffUris.contains(d.uri);
        final cache = state.diffs.reviewImageCache;
        return ReviewDiffFile(
          uri: d.uri,
          filePath: fsPath,
          fileName: d.displayName,
          displayDir: relDir,
          diff: const ComputedDiff(rawRows: [], addedCount: 0, removedCount: 0),
          collapsed: collapsed,
          accepted: state.diffs.acceptedDiffsByUri.containsKey(d.uri),
          customCardBuilder: collapsed
              ? null
              : (_) => ReviewImageCard(
                  key: ValueKey(d.uri),
                  filePath: fsPath,
                  revision: d,
                  cache: cache,
                  generation: cache.generation,
                  displayDir: relDir,
                  onCollapse: () =>
                      state.updatePanel(() => state.diffs.collapsedDiffUris.add(d.uri)),
                  onOpenFile: () {
                    ctrl.openFile(d.uri);
                    state.onTabChanged(InspectorTab.files);
                  },
                ),
        );
      }
      final collapsed = state.diffs.collapsedDiffUris.contains(d.uri);
      // Allow synchronous small-file diffing only for the first 12 files so
      // opening Review on 60+ files never blocks Frame 1 with dozens of
      // offscreen diff computations.
      final cachedDiff = state.diffs.cachedDiffOrScheduleAsync(
        d,
        schedule: i < 12 &&
            d.originalContent.length + d.modifiedContent.length <
                asyncInspectorDiffThreshold,
      );
      cachedDiffs[i] = cachedDiff;
      if (cachedDiff == null) {
        reviewTotalsPartial = true;
      }
      final failed = state.diffs.diffFailed(d.uri);
      final oversized =
          state.diffs.isOversized(d.uri) ||
          state.diffs.isStatsOversized(d.uri) ||
          estimatedDiffBytesForItem(d) > ReviewDiffStore.visibleDiffMaxBytes;
      final evicted =
          cachedDiff == null &&
          state.diffs.wasRequested(d.uri) &&
          !state.diffs.isPending(d.uri);
      final message = oversized
          ? context.tr('Diff exceeds the Review size limit. Showing file excerpts.')
          : failed
          ? context.tr('Could not compute diff for {0}.', [d.displayName])
          : evicted
          ? context.tr('Collapse and expand this file to reload its diff.')
          : null;
      final isLarge =
          d.originalContent.length + d.modifiedContent.length >=
          asyncInspectorDiffThreshold;
      final willLoadAsync =
          !collapsed &&
          cachedDiff == null &&
          !failed &&
          !oversized &&
          !evicted &&
          !state.diffs.wasEvicted(d.uri) &&
          isLarge &&
          !ctrl.isInTray;
      return ReviewDiffFile(
        uri: d.uri,
        filePath: fsPath,
        fileName: d.displayName,
        displayDir: relDir,
        diff:
            cachedDiff ??
            ComputedDiff(
              // A status row has no line number or hunk actions.
              rawRows: message == null || collapsed
                  ? const []
                  : [
                      DiffRow(kind: DiffRowKind.context, text: message),
                      if (oversized) ...[
                        _diffExcerpt(context.tr('Before'), d.originalContent),
                        _diffExcerpt(context.tr('After'), d.modifiedContent),
                      ],
                    ],
              addedCount: 0,
              removedCount: 0,
            ),
        loading: !collapsed && (state.diffs.isPending(d.uri) || willLoadAsync),
        collapsed: collapsed,
        accepted: state.diffs.acceptedDiffsByUri.containsKey(d.uri),
      );
    }, growable: false);

    var reviewTotalAdded = 0;
    var reviewTotalRemoved = 0;
    var allStatsReady = true;
    var hasOversizedDiff = false;
    var hasTextDiff = false;
    for (var i = 0; i < diffs.length; i++) {
      final d = diffs[i];
      final rf = reviewFiles[i];
      if (rf.customCardBuilder != null ||
          AgyController.classifyFilePreviewKind(rf.filePath) ==
              FilePreviewKind.image) {
        continue;
      }
      hasTextDiff = true;
      final cachedDiff = cachedDiffs[i];
      if (cachedDiff != null) {
        reviewTotalAdded += cachedDiff.addedCount;
        reviewTotalRemoved += cachedDiff.removedCount;
      } else {
        final counts = state.diffs.diffStatsOrScheduleAsync(d, pump: false);
        if (counts != null) {
          reviewTotalAdded += counts.added;
          reviewTotalRemoved += counts.removed;
        } else {
          allStatsReady = false;
          if (state.diffs.isStatsOversized(d.uri) ||
              state.diffs.isOversized(d.uri)) {
            hasOversizedDiff = true;
          }
        }
      }
    }
    final activeId = ctrl.activeCascadeId;
    final diffVersion = state.diffs.diffVersion;
    final fullUnfiltered = state.diffs.selectedTurnStepIndex == null;
    final usedStableFallback =
        fullUnfiltered &&
        !allStatsReady &&
        !hasOversizedDiff &&
        state.diffs.lastStableOverviewTotals?.cascadeId == activeId &&
        state.diffs.lastStableOverviewTotals?.diffVersion == diffVersion;
    if (fullUnfiltered && allStatsReady) {
      state.diffs.lastStableOverviewTotals = (
        cascadeId: activeId,
        diffVersion: diffVersion,
        added: reviewTotalAdded,
        removed: reviewTotalRemoved,
      );
    } else if (usedStableFallback) {
      reviewTotalAdded = state.diffs.lastStableOverviewTotals!.added;
      reviewTotalRemoved = state.diffs.lastStableOverviewTotals!.removed;
    }
    reviewTotalsPartial =
        hasOversizedDiff ||
        (!allStatsReady && hasTextDiff && !usedStableFallback);

    if (state.diffs.needsVisibilityScheduling()) {
      _scheduleVisibleDiffs();
    }
    final layout = LayoutBuilder(
      builder: (context, constraints) {
        final canShowSidebar = constraints.maxWidth >= 520;
        final showWideSidebar = canShowSidebar && state.showReviewSidebar;
        final showNarrowSidebar =
            !canShowSidebar && state.showReviewSidebarNarrow;
        final sidebarOpen = showWideSidebar || showNarrowSidebar;
        final isDark = Theme.of(context).brightness == Brightness.dark;
        final drawerWidth = 224.0.clamp(
          180.0,
          (constraints.maxWidth * 0.85).clamp(180.0, 240.0),
        );
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            toolbar(
              context,
              turns,
              selectedTurn?.label ??
                  (state.diffs.selectedTurnStepIndex == null
                      ? null
                      : context.tr('Turn unavailable')),
              allDiffs.length,
              reviewTotalAdded,
              reviewTotalRemoved,
              reviewTotalsPartial,
              diffs,
              allCollapsed,
              canShowSidebar,
              sidebarOpen,
            ),
            if (state.diffs.selectedTurnStepIndex != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
                child: Text(
                  context.tr('Turn selection filters only the file list; diffs remain cumulative.'),
                  style: textTheme.labelSmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
            if (activeUri == null)
              Expanded(
                child: Center(
                  child: Text(
                    context.tr('No file diffs match the selected turn.'),
                    textAlign: TextAlign.center,
                    style: textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              )
            else if (canShowSidebar)
              Expanded(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(
                      child: _diffList(
                        context,
                        reviewFiles,
                        diffs,
                        snapshotsByUri,
                        showWideSidebar,
                      ),
                    ),
                    if (showWideSidebar) ...[
                      VerticalDivider(
                        width: 1,
                        thickness: 1,
                        color: scheme.outlineVariant.withValues(alpha: 0.3),
                      ),
                      _agentEdits(
                        context,
                        diffs,
                        activeUri,
                        closeAfterSelect: false,
                      ),
                    ],
                  ],
                ),
              )
            else
              Expanded(
                child: Stack(
                  children: [
                    Positioned.fill(
                      child: _diffList(
                        context,
                        reviewFiles,
                        diffs,
                        snapshotsByUri,
                        false,
                      ),
                    ),
                    if (showNarrowSidebar) ...[
                      Positioned.fill(
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () => state.updatePanel(
                            () => state.showReviewSidebarNarrow = false,
                          ),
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
                              color: scheme.outlineVariant.withValues(
                                alpha: 0.4,
                              ),
                            ),
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: _agentEdits(
                            context,
                            diffs,
                            activeUri,
                            closeAfterSelect: true,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
          ],
        );
      },
    );
    return NotificationListener<Notification>(
      onNotification: (notification) {
        if (notification is ScrollNotification ||
            notification is ScrollMetricsNotification) {
          _scheduleVisibleDiffs(fromScroll: true);
        }
        return false;
      },
      child: layout,
    );
  }

  DiffRow _diffExcerpt(String label, String content) {
    const limit = 160;
    final excerpt = String.fromCharCodes(content.runes.take(limit));
    final text = excerpt.replaceAll(RegExp(r'[\r\n]+'), ' ');
    final suffix = content.length > excerpt.length ? '…' : '';
    return DiffRow(kind: DiffRowKind.context, text: '$label  $text$suffix');
  }

  Widget toolbar(
    BuildContext context,
    List<({int stepIndex, String label, Set<String> fileUris})> turns,
    String? turnLabel,
    int fileCount,
    int reviewTotalAdded,
    int reviewTotalRemoved,
    bool reviewTotalsPartial,
    List<FileDiffItem> diffs,
    bool allCollapsed,
    bool canShowSidebar,
    bool sidebarOpen,
  ) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 2, 12, 8),
      child: Wrap(
        spacing: 6,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          _turnSelector(context, turns, turnLabel, fileCount),
          if (reviewTotalAdded > 0 ||
              reviewTotalRemoved > 0 ||
              reviewTotalsPartial)
            InspectorDiffTotals(
              added: reviewTotalAdded,
              removed: reviewTotalRemoved,
              partial: reviewTotalsPartial,
            ),
          Wrap(
            spacing: 4,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _commitButton(context),
              if (diffs.isNotEmpty)
                IconButton(
                  tooltip: state.wrapReviewLines
                      ? context.tr('Disable line wrap')
                      : context.tr('Wrap long lines'),
                  iconSize: 16,
                  onPressed: () => state.updatePanel(
                    () => state.wrapReviewLines = !state.wrapReviewLines,
                  ),
                  icon: Icon(
                    Symbols.wrap_text_rounded,
                    color: state.wrapReviewLines
                        ? scheme.primary
                        : scheme.onSurfaceVariant,
                  ),
                ),
              if (diffs.isNotEmpty)
                IconButton(
                  tooltip: state.expandAllDiffHunks
                      ? context.tr('Collapse unchanged lines')
                      : context.tr('Expand all lines'),
                  iconSize: 16,
                  onPressed: () => state.updatePanel(
                    () =>
                        state.expandAllDiffHunks = !state.expandAllDiffHunks,
                  ),
                  icon: Icon(
                    state.expandAllDiffHunks
                        ? Symbols.unfold_less_rounded
                        : Symbols.unfold_more_rounded,
                    color: state.expandAllDiffHunks
                        ? scheme.primary
                        : scheme.onSurfaceVariant,
                  ),
                ),
              if (diffs.isNotEmpty)
                IconButton(
                  tooltip: allCollapsed
                      ? context.tr('Expand all files')
                      : context.tr('Collapse all files'),
                  iconSize: 16,
                  onPressed: () => state.updatePanel(() {
                    if (allCollapsed) {
                      state.diffs.collapsedDiffUris.clear();
                    } else {
                      state.diffs.collapsedDiffUris.addAll(diffs.map((d) => d.uri));
                    }
                  }),
                  icon: Icon(
                    allCollapsed
                        ? Symbols.expand_more_rounded
                        : Symbols.expand_less_rounded,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              if (diffs.isNotEmpty)
                IconButton(
                  tooltip: context.tr('Toggle sidebar'),
                  iconSize: 17,
                  style: sidebarOpen
                      ? IconButton.styleFrom(
                          backgroundColor: scheme.surfaceContainerHigh,
                        )
                      : null,
                  onPressed: () => state.updatePanel(() {
                    if (canShowSidebar) {
                      state.showReviewSidebar = !state.showReviewSidebar;
                    } else {
                      state.showReviewSidebarNarrow =
                          !state.showReviewSidebarNarrow;
                    }
                  }),
                  icon: Icon(
                    Symbols.format_list_bulleted_rounded,
                    color: sidebarOpen
                        ? scheme.onSurface
                        : scheme.onSurfaceVariant,
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _turnSelector(
    BuildContext context,
    List<({int stepIndex, String label, Set<String> fileUris})> turns,
    String? turnLabel,
    int fileCount,
  ) {
    const allAgentEdits = -1;
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 216),
      child: Material(
        color: scheme.surfaceContainer,
        borderRadius: ExpressiveShape.radius(ExpressiveShape.small),
        clipBehavior: Clip.antiAlias,
        child: PopupMenuButton<int>(
          tooltip: context.tr('Filter changes by turn'),
          padding: EdgeInsets.zero,
          position: PopupMenuPosition.under,
          onSelected: (val) => state.updatePanel(
            () => state.diffs.selectTurn(val == allAgentEdits ? null : val),
          ),
          itemBuilder: (_) => [
            PopupMenuItem<int>(
              value: allAgentEdits,
              child: Text(context.tr('Agent edits ({0})', [fileCount])),
            ),
            if (turns.isNotEmpty)
              PopupMenuItem<int>(
                enabled: false,
                height: 28,
                child: Text(
                  context.tr('Turn filters only the file list'),
                  style: textTheme.labelSmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
            for (final t in turns.reversed)
              PopupMenuItem<int>(
                value: t.stepIndex,
                child: Text(
                  t.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
          ],
          child: Container(
            constraints: const BoxConstraints(minHeight: 34),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: Text(
                    turnLabel ?? context.tr('Agent edits ({0})', [fileCount]),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: textTheme.labelMedium?.copyWith(
                      color: scheme.onSurface,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                Icon(
                  Symbols.keyboard_arrow_down_rounded,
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

  Widget _commitButton(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return Material(
      color: scheme.surfaceContainerHigh,
      shape: RoundedRectangleBorder(
        borderRadius: ExpressiveShape.radius(ExpressiveShape.small),
        side: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.45)),
      ),
      clipBehavior: Clip.antiAlias,
      child: IntrinsicHeight(
        child: Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            InkWell(
              onTap: () => state.git.showQuickCommitDialog(context, ctrl),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 30),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                  child: Align(
                    widthFactor: 1,
                    child: Text(
                      context.tr('Commit'),
                      style: textTheme.labelMedium?.copyWith(
                        color: scheme.onSurface,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ),
              ),
            ),
            VerticalDivider(
              width: 1,
              thickness: 1,
              indent: 6,
              endIndent: 6,
              color: scheme.outlineVariant.withValues(alpha: 0.45),
            ),
            PopupMenuButton<String>(
              tooltip: context.tr('Commit & Git options'),
              padding: EdgeInsets.zero,
              position: PopupMenuPosition.under,
              onSelected: (action) {
                if (action == 'commit') {
                  state.git.showQuickCommitDialog(context, ctrl);
                } else if (action == 'git') {
                  state.onTabChanged(InspectorTab.git);
                } else if (action == 'refresh') {
                  ctrl.refreshActiveDiffs();
                }
              },
              itemBuilder: (_) => [
                PopupMenuItem(value: 'commit', child: Text(context.tr('Commit changes…'))),
                PopupMenuItem(value: 'git', child: Text(context.tr('Open Git panel'))),
                PopupMenuItem(value: 'refresh', child: Text(context.tr('Refresh diffs'))),
              ],
              child: SizedBox(
                width: 28,
                child: Icon(
                  Symbols.keyboard_arrow_down_rounded,
                  size: 16,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _diffList(
    BuildContext context,
    List<ReviewDiffFile> reviewFiles,
    List<FileDiffItem> diffs,
    Map<String, ReviewDiffSnapshot> snapshotsByUri,
    bool showSidebar,
  ) {
    return RepaintBoundary(
      child: VirtualizedReviewDiffList(
        key: state.diffs.reviewListKey,
        scrollController: state.diffScrollCtrl,
        files: reviewFiles,
        fontSize: ctrl.settings.codeFontSize - 0.5,
        expandAllHunks: state.expandAllDiffHunks,
        wrapLines: state.wrapReviewLines,
        padding: EdgeInsets.fromLTRB(10, 0, showSidebar ? 6 : 10, 14),
        onToggleFileCollapse: (uri) => state.updatePanel(() {
          if (state.diffs.collapsedDiffUris.contains(uri)) {
            state.diffs.collapsedDiffUris.remove(uri);
            state.diffs.allowRetry(uri);
          } else {
            state.diffs.collapsedDiffUris.add(uri);
          }
        }),
        onAcceptFile: (uri) => state.updatePanel(() {
          final snapshot = snapshotsByUri[uri];
          if (snapshot == null) return;
          if (state.diffs.acceptedDiffsByUri.remove(uri) == null) {
            state.diffs.acceptedDiffsByUri[uri] = snapshot;
            state.diffs.collapsedDiffUris.add(uri);
          }
        }),
        onRevertFile: ctrl.activeIsCloud
            ? null
            : (uri) async {
          final target = diffs.where((d) => d.uri == uri).firstOrNull;
          if (target == null) return;
          final confirmed = await showManagedDialog<bool>(
            context: context,
            builder: (dCtx) => AlertDialog(
              title: Text(dCtx.tr('Revert {0}?', [target.displayName])),
              content: Text(
                dCtx.tr('This restores the file on disk to its state before the agent edited it.'),
              ),
              actions: [
                TextButton(
                  onPressed: () => popRouteOnce(dCtx, false),
                  child: Text(dCtx.tr('Cancel')),
                ),
                FilledButton(
                  onPressed: () => popRouteOnce(dCtx, true),
                  child: Text(dCtx.tr('Revert')),
                ),
              ],
            ),
          );
          if (confirmed == true) {
            final ok = await ctrl.revertFileDiff(target);
            if (context.mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text(
                    ok
                        ? context.tr('Reverted {0}', [target.displayName])
                        : ctrl.lastError ?? context.tr('Revert failed'),
                  ),
                  duration: const Duration(seconds: 2),
                ),
              );
            }
          }
        },
        onRevertHunk: (ctrl.activeIsCloud || ctrl.activeRemote != null)
            ? null
            : (uri, hunkIdx) async {
          if (state.confirmingRevertHunk) return;
          final target = diffs.where((d) => d.uri == uri).firstOrNull;
          final rendered = reviewFiles
              .where((file) => file.uri == uri)
              .firstOrNull;
          if (target == null || rendered == null || rendered.loading) return;
          final generation = ctrl.workspaceGeneration;
          final String? patched;
          try {
            patched = revertReviewHunkContent(
              target,
              hunkIdx,
              precomputedDiff: rendered.diff,
            );
          } on RangeError {
            if (context.mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text(
                    context.tr('Hunk {0} is out of date in {1}', [hunkIdx + 1, target.displayName]),
                  ),
                  duration: const Duration(seconds: 2),
                ),
              );
            }
            return;
          }
          state.confirmingRevertHunk = true;
          bool? confirmed;
          try {
            confirmed = await showManagedDialog<bool>(
              context: context,
              builder: (dCtx) => AlertDialog(
                title: Text(dCtx.tr('Revert hunk {0} in {1}?', [hunkIdx + 1, target.displayName])),
                content: Text(
                  patched == null
                      ? dCtx.tr('This deletes the newly created file from disk.')
                      : dCtx.tr('This restores hunk {0} on disk to its state before the agent edited it.', [hunkIdx + 1]),
                ),
                actions: [
                  TextButton(
                    onPressed: () => popRouteOnce(dCtx, false),
                    child: Text(dCtx.tr('Cancel')),
                  ),
                  FilledButton(
                    onPressed: () => popRouteOnce(dCtx, true),
                    child: Text(dCtx.tr('Revert')),
                  ),
                ],
              ),
            );
          } finally {
            state.confirmingRevertHunk = false;
          }
          if (confirmed != true ||
              !context.mounted ||
              state.activeTab != InspectorTab.diffs ||
              !identical(state.controller, ctrl) ||
              ctrl.workspaceGeneration != generation) {
            return;
          }
          final currentTarget = ctrl.activeDiffs
              .where((d) => d.uri == uri)
              .firstOrNull;
          if (currentTarget == null ||
              currentTarget.isNewFile != target.isNewFile ||
              snapshotOf(currentTarget) != snapshotOf(target)) {
            return;
          }
          final ok = await ctrl.revertFileDiff(currentTarget, patched: patched);
          if (context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(
                  ok
                      ? context.tr('Reverted hunk {0} in {1}', [hunkIdx + 1, target.displayName])
                      : ctrl.lastError ?? context.tr('Revert failed'),
                ),
                duration: const Duration(seconds: 2),
              ),
            );
          }
        },
        onOpenFile: (uri) {
          ctrl.openFile(uri);
          state.onTabChanged(InspectorTab.files);
        },
        onCopyPath: (fsPath) {
          Clipboard.setData(ClipboardData(text: fsPath));
          if (context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(context.tr('Path copied to clipboard')),
                duration: Duration(seconds: 2),
              ),
            );
          }
        },
        onStartLineComment: () {
          state.reviewCommentTarget = ctrl.captureChatDraft();
        },
        onAddLineComment: (uri, fsPath, lineNo, comment) {
          _appendReviewComment(
            context,
            fsPath: fsPath,
            lineNo: lineNo,
            comment: comment,
            isOriginalLine: false,
          );
        },
        onAddRemovedLineComment: (uri, fsPath, lineNo, comment) {
          _appendReviewComment(
            context,
            fsPath: fsPath,
            lineNo: lineNo,
            comment: comment,
            isOriginalLine: true,
          );
        },
      ),
    );
  }

  void _appendReviewComment(
    BuildContext context, {
    required String fsPath,
    required int lineNo,
    required String comment,
    required bool isOriginalLine,
  }) {
    final location = isOriginalLine
        ? context.tr('{0} (original line {1})', [fsPath, lineNo])
        : '$fsPath#L$lineNo';
    final fileName = p.basename(fsPath);
    final displayLocation = isOriginalLine
        ? context.tr('{0} (original line {1})', [fileName, lineNo])
        : '$fileName:$lineNo';
    final added = ctrl.appendToChatDraft(
      '@$location $comment',
      target: state.reviewCommentTarget,
    );
    if (added && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(context.tr('Added review comment on {0} to chat draft', [displayLocation])),
          duration: const Duration(seconds: 2),
        ),
      );
    }
  }

  Widget _agentEdits(
    BuildContext context,
    List<FileDiffItem> diffs,
    String activeUri, {
    required bool closeAfterSelect,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return RepaintBoundary(
      child: Container(
        width: closeAfterSelect ? null : 212,
        padding: const EdgeInsets.fromLTRB(8, 6, 8, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 2, 8, 6),
              child: Text(
                context.tr('Agent Edits'),
                style: textTheme.labelMedium?.copyWith(
                  color: scheme.onSurfaceVariant,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            Expanded(
              child: SmoothScroll(
                builder: (context, editsScrollCtrl) => ListView.builder(
                  controller: editsScrollCtrl,
                  itemCount: diffs.length,
                  itemBuilder: (context, i) {
                  final d = diffs[i];
                  final isSelected = d.uri == activeUri;
                  final relDir = state.relativeDirFor(d.uri, ctrl);
                  final selectedColor = scheme.onSecondaryContainer;
                  final itemRadius = ExpressiveShape.radius(
                    ExpressiveShape.medium,
                  );
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 2),
                    child: DecoratedBox(
                      decoration: isSelected
                          ? BoxDecoration(
                              color: scheme.secondaryContainer,
                              borderRadius: itemRadius,
                            )
                          : const BoxDecoration(),
                      child: InkWell(
                        borderRadius: itemRadius,
                        onTap: () {
                          state.updatePanel(() {
                            state.diffs.selectedDiffUri = d.uri;
                            state.diffs.collapsedDiffUris.remove(d.uri);
                            state.diffs.allowRetry(d.uri);
                            if (closeAfterSelect) {
                              state.showReviewSidebarNarrow = false;
                            }
                          });
                          WidgetsBinding.instance.addPostFrameCallback((_) {
                            if (state.mounted) state.scrollToDiffFile(d.uri);
                          });
                        },
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                          child: Row(
                            children: [
                              AgyFileIcon(
                                d.uri,
                                size: 13,
                                color: isSelected ? selectedColor : null,
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Tooltip(
                                  message: fileUriToPath(d.uri),
                                  excludeFromSemantics: true,
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        d.displayName,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: textTheme.labelMedium?.copyWith(
                                          color: isSelected
                                              ? selectedColor
                                              : scheme.onSurface,
                                        ),
                                      ),
                                      if (relDir.isNotEmpty)
                                        Text(
                                          relDir,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: textTheme.bodySmall?.copyWith(
                                            color: isSelected
                                                ? selectedColor
                                                : scheme.onSurfaceVariant,
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                              ),
                              const SizedBox(width: 4),
                              Builder(
                                builder: (_) {
                                  final isNew = d.isNewFile;
                                  final isDel =
                                      d.modifiedContent.isEmpty &&
                                      d.originalContent.isNotEmpty;
                                  final letter = isNew
                                      ? 'U'
                                      : (isDel ? 'D' : 'M');
                                  final color = isSelected
                                      ? selectedColor
                                      : isNew
                                      ? diffAddedForeground(scheme.brightness)
                                      : isDel
                                      ? diffRemovedForeground(scheme.brightness)
                                      : scheme.primary;
                                  return Text(
                                    letter,
                                    style: textTheme.labelSmall?.copyWith(
                                      fontFamily: kCodeFontFamily,
                                      fontWeight: FontWeight.w700,
                                      color: color,
                                    ),
                                  );
                                },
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
            ),
          ],
        ),
      ),
    );
  }
}
