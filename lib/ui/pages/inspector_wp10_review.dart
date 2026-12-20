part of 'inspector_panel.dart';

typedef _ReviewImageKey = ({String path, int mtimeMs, FileDiffItem revision});

class _ReviewImageCache {
  static const _maxEntries = 16;
  static const _maxBytes = 8 * 1024 * 1024;
  final _entries = <_ReviewImageKey, Uint8List>{};

  static Future<Uint8List?> _readFileBytesCapped(File file, int maxBytes) async {
    Uint8List? singleChunk;
    BytesBuilder? builder;
    var total = 0;
    await for (final chunk in file.openRead()) {
      total += chunk.length;
      if (total > maxBytes) return null;
      if (builder == null && singleChunk == null && chunk is Uint8List) {
        singleChunk = chunk;
      } else {
        builder ??= BytesBuilder(copy: false);
        if (singleChunk != null) {
          builder.add(singleChunk);
          singleChunk = null;
        }
        builder.add(chunk);
      }
    }
    return builder?.takeBytes() ?? singleChunk;
  }
  int _bytes = 0;
  int generation = 0;

  void clear() {
    generation++;
    _entries.clear();
    _bytes = 0;
  }

  void _remove(_ReviewImageKey key) {
    _bytes -= _entries.remove(key)?.lengthInBytes ?? 0;
  }

  Future<Uint8List?> load(
    String path,
    FileDiffItem revision,
    bool Function() isCurrent,
  ) async {
    try {
      final file = File(path);
      final stat = await file.stat();
      if (!isCurrent()) return null;
      final key = (
        path: path,
        mtimeMs: stat.modified.millisecondsSinceEpoch,
        revision: revision,
      );
      final exists = stat.type == FileSystemEntityType.file;
      for (final stale
          in _entries.keys
              .where((entry) => entry.path == path && (!exists || entry != key))
              .toList()) {
        _remove(stale);
      }
      if (!exists) return null;
      final cached = _entries.remove(key);
      if (cached != null) {
        _entries[key] = cached;
        return cached;
      }

      if (stat.size <= 0 || stat.size > _maxBytes) {
        _remove(key);
        return null;
      }

      final bytes = await _readFileBytesCapped(file, _maxBytes);
      if (!isCurrent() || bytes == null || bytes.isEmpty) return null;
      if (bytes.lengthInBytes <= _maxBytes) {
        _remove(key);
        while (_entries.length >= _maxEntries ||
            _bytes + bytes.lengthInBytes > _maxBytes) {
          _remove(_entries.keys.first);
        }
        _entries[key] = bytes;
        _bytes += bytes.lengthInBytes;
      }
      return bytes;
    } on FileSystemException catch (e) {
      reportCaughtError('REVIEW_IMAGE', e, null, 'DEBUG');
      return null;
    }
  }
}

class _ReviewImageCard extends StatefulWidget {
  const _ReviewImageCard({
    super.key,
    required this.filePath,
    required this.revision,
    required this.cache,
    required this.generation,
    required this.displayDir,
    required this.onOpenFile,
    required this.onCollapse,
  });

  final String filePath;
  final FileDiffItem revision;
  final _ReviewImageCache cache;
  final int generation;
  final String displayDir;
  final VoidCallback onOpenFile;
  final VoidCallback onCollapse;

  @override
  State<_ReviewImageCard> createState() => _ReviewImageCardState();
}

class _ReviewImageCardState extends State<_ReviewImageCard> {
  ScrollPosition? _position;
  bool _visibilityCheckScheduled = false;
  Object? _request;
  Uint8List? _bytes;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final position = Scrollable.maybeOf(context)?.position;
    if (position != _position) {
      _position?.removeListener(_scheduleVisibilityCheck);
      _position = position;
      _position?.addListener(_scheduleVisibilityCheck);
    }
    _scheduleVisibilityCheck();
  }

  @override
  void didUpdateWidget(covariant _ReviewImageCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.revision != widget.revision ||
        oldWidget.cache != widget.cache ||
        oldWidget.generation != widget.generation) {
      _request = null;
      _bytes = null;
    }
    _scheduleVisibilityCheck();
  }

  @override
  void dispose() {
    _position?.removeListener(_scheduleVisibilityCheck);
    super.dispose();
  }

  void _scheduleVisibilityCheck() {
    if (_visibilityCheckScheduled) return;
    _visibilityCheckScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _visibilityCheckScheduled = false;
      if (mounted) _loadIfVisible();
    });
  }

  Future<void> _loadIfVisible() async {
    // Review's custom slivers mount their children even outside the viewport.
    final box = context.findRenderObject();
    final viewport = RenderAbstractViewport.maybeOf(box);
    final bounds = box is RenderBox && box.hasSize && viewport != null
        ? MatrixUtils.transformRect(
            box.getTransformTo(viewport),
            box.paintBounds,
          )
        : Rect.zero;
    if (!bounds.isFinite ||
        viewport == null ||
        !bounds.overlaps(viewport.paintBounds)) {
      _request = null;
      if (_bytes != null) setState(() => _bytes = null);
      return;
    }
    final cache = widget.cache;
    final generation = cache.generation;
    if (_request != null) return;
    final request = _request = Object();
    bool isCurrent() =>
        mounted &&
        identical(request, _request) &&
        generation == cache.generation;
    final bytes = await cache.load(widget.filePath, widget.revision, isCurrent);
    if (isCurrent()) {
      if (bytes != null) setState(() => _bytes = bytes);
    } else if (mounted && identical(request, _request)) {
      _request = null;
    }
  }

  @override
  Widget build(BuildContext context) => VisualImageDiffCard(
    filePath: widget.filePath,
    fileName: widget.revision.displayName,
    displayDir: widget.displayDir,
    afterBytes: _bytes,
    beforeUnavailable: true,
    afterLabel: 'On disk',
    onOpenFile: widget.onOpenFile,
    onCollapse: widget.onCollapse,
  );
}

class _InspectorReviewTab extends StatelessWidget {
  const _InspectorReviewTab(this.ctrl, this.state);

  final AgyController ctrl;
  final _InspectorPanelState state;

  void _scheduleVisibleDiffs() {
    if (state._reviewVisibilityCheckScheduled) return;
    state._reviewVisibilityCheckScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      state._reviewVisibilityCheckScheduled = false;
      if (!state.mounted ||
          state.widget.activeTab != InspectorTab.diffs ||
          state.widget.controller.isInTray) {
        return;
      }
      final list =
          state._reviewListKey.currentWidget as VirtualizedReviewDiffList?;
      final viewport = state._reviewViewport();
      if (list == null || viewport == null) return;

      final wanted = <String>{};
      var index = 0;
      var sliver = viewport.firstChild;
      if (sliver != null && list.padding.top > 0) {
        sliver = viewport.childAfter(sliver);
      }
      while (sliver != null && index < list.files.length) {
        if (sliver is RenderSliverToBoxAdapter) {
          // The list ends each card with an unpadded gap sliver.
          index++;
        } else if (sliver.geometry?.visible ?? false) {
          final file = list.files[index];
          if (!file.collapsed) wanted.add(file.uri);
        }
        sliver = viewport.childAfter(sliver);
      }
      final selected = state._selectedDiffUri;
      if (selected != null &&
          list.files.any((file) => file.uri == selected && !file.collapsed)) {
        wanted.add(selected);
      }

      final pendingBefore = state._diffJobs.length;
      final oversizedBefore = state._oversizedDiffUris.length;
      state._diffJobs.removeWhere(
        (uri, job) => !job.started && !wanted.contains(uri),
      );
      state._reviewDiffRequests.retainAll(wanted);
      state._oversizedDiffUris.retainAll(wanted);
      var changed =
          pendingBefore != state._diffJobs.length ||
          oversizedBefore != state._oversizedDiffUris.length;
      for (final diff in state.widget.controller.activeDiffs) {
        if (!wanted.contains(diff.uri) ||
            diff.originalContent.length + diff.modifiedContent.length <
                _asyncInspectorDiffThreshold ||
            AgyController.classifyFilePreviewKind(fileUriToPath(diff.uri)) ==
                FilePreviewKind.image ||
            !state._reviewDiffRequests.add(diff.uri)) {
          continue;
        }
        if (state._cachedDiffOrScheduleAsync(diff) == null) changed = true;
      }
      if (changed) state._update(() {});
    });
    WidgetsBinding.instance.ensureVisualUpdate();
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
    final snapshotsByUri = {for (final d in allDiffs) d.uri: _snapshotOf(d)};
    state._acceptedDiffsByUri.removeWhere((uri, snapshot) {
      if (snapshotsByUri[uri] == snapshot) return false;
      state._collapsedDiffUris.remove(uri);
      return true;
    });

    if (allDiffs.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            'No file diffs in the active conversation yet.',
            textAlign: TextAlign.center,
            style: textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        ),
      );
    }

    final turns = state._collectReviewTurns(ctrl);
    final selectedTurn = state._selectedTurnStepIndex == null
        ? null
        : turns
              .where((t) => t.stepIndex == state._selectedTurnStepIndex)
              .firstOrNull;
    final diffs = state._selectedTurnStepIndex == null
        ? allDiffs
        : allDiffs
              .where(
                (d) =>
                    selectedTurn?.fileUris.contains(
                      _reviewPathKey(fileUriToPath(d.uri)),
                    ) ??
                    false,
              )
              .toList();

    final activeUri = diffs.any((d) => d.uri == state._selectedDiffUri)
        ? state._selectedDiffUri!
        : diffs.firstOrNull?.uri;
    final allCollapsed = diffs.every(
      (d) => state._collapsedDiffUris.contains(d.uri),
    );

    final reviewFiles = diffs.map((d) {
      final fsPath = fileUriToPath(d.uri);
      final relDir = state._relativeDirFor(d.uri, ctrl);
      final isImg =
          AgyController.classifyFilePreviewKind(fsPath) ==
          FilePreviewKind.image;
      if (isImg) {
        final collapsed = state._collapsedDiffUris.contains(d.uri);
        final cache = state._reviewImageCache;
        return ReviewDiffFile(
          uri: d.uri,
          filePath: fsPath,
          fileName: d.displayName,
          displayDir: relDir,
          diff: const ComputedDiff(rawRows: [], addedCount: 0, removedCount: 0),
          collapsed: collapsed,
          accepted: state._acceptedDiffsByUri.containsKey(d.uri),
          customCardBuilder: collapsed
              ? null
              : (_) => _ReviewImageCard(
                  key: ValueKey(d.uri),
                  filePath: fsPath,
                  revision: d,
                  cache: cache,
                  generation: cache.generation,
                  displayDir: relDir,
                  onCollapse: () =>
                      state._update(() => state._collapsedDiffUris.add(d.uri)),
                  onOpenFile: () {
                    ctrl.openFile(d.uri);
                    state.widget.onTabChanged(InspectorTab.files);
                  },
                ),
        );
      }
      final collapsed = state._collapsedDiffUris.contains(d.uri);
      final cachedDiff = state._cachedDiffOrScheduleAsync(d, schedule: false);
      final failed = state._diffFailed(d.uri);
      final oversized = state._oversizedDiffUris.contains(d.uri);
      final evicted =
          cachedDiff == null &&
          state._reviewDiffRequests.contains(d.uri) &&
          !state._diffJobs.containsKey(d.uri);
      final message = oversized
          ? 'Diff exceeds the Review size limit. Showing file excerpts.'
          : failed
          ? 'Could not compute diff for ${d.displayName}.'
          : evicted
          ? 'Collapse and expand this file to reload its diff.'
          : null;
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
                        _diffExcerpt('Before', d.originalContent),
                        _diffExcerpt('After', d.modifiedContent),
                      ],
                    ],
              addedCount: 0,
              removedCount: 0,
            ),
        loading: !collapsed && state._diffJobs.containsKey(d.uri),
        collapsed: collapsed,
        accepted: state._acceptedDiffsByUri.containsKey(d.uri),
      );
    }).toList();

    var reviewTotalAdded = 0;
    var reviewTotalRemoved = 0;
    for (final rf in reviewFiles) {
      reviewTotalAdded += rf.diff.addedCount;
      reviewTotalRemoved += rf.diff.removedCount;
    }

    _scheduleVisibleDiffs();
    final layout = LayoutBuilder(
      builder: (context, constraints) {
        final canShowSidebar = constraints.maxWidth >= 520;
        final showSidebar = state._showReviewSidebar && canShowSidebar;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _toolbar(
              context,
              turns,
              selectedTurn?.label ??
                  (state._selectedTurnStepIndex == null
                      ? null
                      : 'Turn unavailable'),
              allDiffs.length,
              reviewTotalAdded,
              reviewTotalRemoved,
              diffs,
              allCollapsed,
              canShowSidebar,
            ),
            if (activeUri == null)
              Expanded(
                child: Center(
                  child: Text(
                    'No file diffs match the selected turn.',
                    textAlign: TextAlign.center,
                    style: textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              )
            else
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
                        showSidebar,
                      ),
                    ),
                    if (showSidebar) _agentEdits(context, diffs, activeUri),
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
          _scheduleVisibleDiffs();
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

  Widget _toolbar(
    BuildContext context,
    List<({int stepIndex, String label, Set<String> fileUris})> turns,
    String? turnLabel,
    int fileCount,
    int reviewTotalAdded,
    int reviewTotalRemoved,
    List<FileDiffItem> diffs,
    bool allCollapsed,
    bool canShowSidebar,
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
          if (reviewTotalAdded > 0 || reviewTotalRemoved > 0)
            _InspectorDiffTotals(
              added: reviewTotalAdded,
              removed: reviewTotalRemoved,
            ),
          Wrap(
            spacing: 4,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _commitButton(context),
              if (diffs.isNotEmpty)
                IconButton(
                  tooltip: state._expandAllDiffHunks
                      ? 'Collapse unchanged lines'
                      : 'Expand all lines',
                  iconSize: 16,
                  onPressed: () => state._update(
                    () =>
                        state._expandAllDiffHunks = !state._expandAllDiffHunks,
                  ),
                  icon: Icon(
                    state._expandAllDiffHunks
                        ? Icons.unfold_less_rounded
                        : Icons.unfold_more_rounded,
                    color: state._expandAllDiffHunks
                        ? scheme.primary
                        : scheme.onSurfaceVariant,
                  ),
                ),
              if (diffs.isNotEmpty)
                IconButton(
                  tooltip: allCollapsed
                      ? 'Expand all files'
                      : 'Collapse all files',
                  iconSize: 16,
                  onPressed: () => state._update(() {
                    if (allCollapsed) {
                      state._collapsedDiffUris.clear();
                    } else {
                      state._collapsedDiffUris.addAll(diffs.map((d) => d.uri));
                    }
                  }),
                  icon: Icon(
                    allCollapsed
                        ? Icons.expand_more_rounded
                        : Icons.expand_less_rounded,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              if (canShowSidebar && diffs.isNotEmpty)
                IconButton(
                  tooltip: state._showReviewSidebar
                      ? 'Hide Agent Edits sidebar'
                      : 'Show Agent Edits sidebar',
                  iconSize: 16,
                  onPressed: () => state._update(
                    () => state._showReviewSidebar = !state._showReviewSidebar,
                  ),
                  icon: Icon(
                    Icons.view_sidebar_outlined,
                    color: state._showReviewSidebar
                        ? scheme.primary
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
    const uncommittedTurn = -1;
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 216),
      child: Material(
        color: scheme.surfaceContainer,
        borderRadius: ExpressiveShape.radius(ExpressiveShape.small),
        clipBehavior: Clip.antiAlias,
        child: PopupMenuButton<int>(
          tooltip: 'Filter changes by turn',
          padding: EdgeInsets.zero,
          position: PopupMenuPosition.under,
          onSelected: (val) => state._update(
            () => state._selectedTurnStepIndex = val == uncommittedTurn
                ? null
                : val,
          ),
          itemBuilder: (_) => [
            PopupMenuItem<int>(
              value: uncommittedTurn,
              child: Text('Uncommitted ($fileCount files)'),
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
                    turnLabel ?? 'Uncommitted',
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
                  Icons.keyboard_arrow_down_rounded,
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
      color: scheme.primary,
      borderRadius: ExpressiveShape.radius(ExpressiveShape.small),
      clipBehavior: Clip.antiAlias,
      child: IntrinsicHeight(
        child: Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            InkWell(
              onTap: () => state._showQuickCommitDialog(context, ctrl),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 34),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 5,
                  ),
                  child: Align(
                    widthFactor: 1,
                    child: Text(
                      'Commit',
                      style: textTheme.labelMedium?.copyWith(
                        color: scheme.onPrimary,
                        fontWeight: FontWeight.w600,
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
              color: scheme.onPrimary.withValues(alpha: 0.25),
            ),
            PopupMenuButton<String>(
              tooltip: 'Commit & Git options',
              padding: EdgeInsets.zero,
              position: PopupMenuPosition.under,
              onSelected: (action) {
                if (action == 'commit') {
                  state._showQuickCommitDialog(context, ctrl);
                } else if (action == 'git') {
                  state.widget.onTabChanged(InspectorTab.git);
                } else if (action == 'refresh') {
                  ctrl.refreshActiveDiffs();
                }
              },
              itemBuilder: (_) => const [
                PopupMenuItem(value: 'commit', child: Text('Commit changes…')),
                PopupMenuItem(value: 'git', child: Text('Open Git panel')),
                PopupMenuItem(value: 'refresh', child: Text('Refresh diffs')),
              ],
              child: SizedBox(
                width: 32,
                child: Icon(
                  Icons.keyboard_arrow_down_rounded,
                  size: 16,
                  color: scheme.onPrimary,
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
    Map<String, _ReviewDiffSnapshot> snapshotsByUri,
    bool showSidebar,
  ) {
    return RepaintBoundary(
      child: VirtualizedReviewDiffList(
        key: state._reviewListKey,
        scrollController: state._diffScrollCtrl,
        files: reviewFiles,
        fontSize: ctrl.settings.codeFontSize - 0.5,
        expandAllHunks: state._expandAllDiffHunks,
        padding: EdgeInsets.fromLTRB(10, 0, showSidebar ? 6 : 10, 14),
        onToggleFileCollapse: (uri) => state._update(() {
          if (state._collapsedDiffUris.contains(uri)) {
            state._collapsedDiffUris.remove(uri);
          } else {
            state._collapsedDiffUris.add(uri);
          }
        }),
        onAcceptFile: (uri) => state._update(() {
          final snapshot = snapshotsByUri[uri];
          if (snapshot == null) return;
          if (state._acceptedDiffsByUri.remove(uri) == null) {
            state._acceptedDiffsByUri[uri] = snapshot;
            state._collapsedDiffUris.add(uri);
          }
        }),
        onRevertFile: (uri) async {
          final target = diffs.where((d) => d.uri == uri).firstOrNull;
          if (target == null) return;
          final confirmed = await showManagedDialog<bool>(
            context: context,
            builder: (dCtx) => AlertDialog(
              title: Text('Revert ${target.displayName}?'),
              content: const Text(
                'This restores the file on disk to its state before the agent edited it.',
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(dCtx).pop(false),
                  child: const Text('Cancel'),
                ),
                FilledButton(
                  onPressed: () => Navigator.of(dCtx).pop(true),
                  child: const Text('Revert'),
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
                        ? 'Reverted ${target.displayName}'
                        : ctrl.lastError ?? 'Revert failed',
                  ),
                  duration: const Duration(seconds: 2),
                ),
              );
            }
          }
        },
        onRevertHunk: (uri, hunkIdx) async {
          final target = diffs.where((d) => d.uri == uri).firstOrNull;
          final rendered = reviewFiles
              .where((file) => file.uri == uri)
              .firstOrNull;
          if (target == null || rendered == null || rendered.loading) return;
          final patched = revertReviewHunkContent(
            target,
            hunkIdx,
            precomputedDiff: rendered.diff,
          );
          final ok = await ctrl.revertFileDiff(target, patched: patched);
          if (context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(
                  ok
                      ? 'Reverted hunk ${hunkIdx + 1} in ${target.displayName}'
                      : ctrl.lastError ?? 'Revert failed',
                ),
                duration: const Duration(seconds: 2),
              ),
            );
          }
        },
        onOpenFile: (uri) {
          ctrl.openFile(uri);
          state.widget.onTabChanged(InspectorTab.files);
        },
        onCopyPath: (fsPath) {
          Clipboard.setData(ClipboardData(text: fsPath));
          if (context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text('Path copied to clipboard'),
                duration: Duration(seconds: 2),
              ),
            );
          }
        },
        onStartLineComment: () {
          state._reviewCommentTarget = ctrl.captureChatDraft();
        },
        onAddLineComment: (uri, fsPath, lineNo, comment) {
          final note = '@$fsPath#L$lineNo $comment';
          final added = ctrl.appendToChatDraft(
            note,
            target: state._reviewCommentTarget,
          );
          final fileName = p.basename(fsPath);
          if (added && context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(
                  'Added review comment on $fileName:$lineNo to chat draft',
                ),
                duration: const Duration(seconds: 2),
              ),
            );
          }
        },
      ),
    );
  }

  Widget _agentEdits(
    BuildContext context,
    List<FileDiffItem> diffs,
    String activeUri,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return Container(
      width: 196,
      padding: const EdgeInsets.fromLTRB(4, 2, 12, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 2, 8, 6),
            child: Text(
              'Agent Edits',
              style: textTheme.labelMedium?.copyWith(
                color: scheme.onSurfaceVariant,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          Expanded(
            child: ListView.builder(
              itemCount: diffs.length,
              itemBuilder: (context, i) {
                final d = diffs[i];
                final isSelected = d.uri == activeUri;
                final relDir = state._relativeDirFor(d.uri, ctrl);
                final selectedColor = scheme.onSecondaryContainer;
                return Padding(
                  padding: const EdgeInsets.only(bottom: 2),
                  child: Material(
                    color: isSelected
                        ? scheme.secondaryContainer
                        : Colors.transparent,
                    borderRadius: ExpressiveShape.radius(ExpressiveShape.small),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      onTap: () {
                        state._update(() {
                          state._selectedDiffUri = d.uri;
                          state._collapsedDiffUris.remove(d.uri);
                          state._reviewDiffRequests.remove(d.uri);
                        });
                        WidgetsBinding.instance.addPostFrameCallback((_) {
                          if (state.mounted) state._scrollToDiffFile(d.uri);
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
                                  crossAxisAlignment: CrossAxisAlignment.start,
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
        ],
      ),
    );
  }
}
