import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/memrova.dart';
import '../../../l10n/strings.dart';
import '../../design/design.dart';
import '../../theme.dart';

enum _MemrovaInspectorSection { context, handoffs, search }

/// Inspector tab for Memrova: inspect prepared branch context, browse/save
/// handoffs, and run hybrid memory + archive searches.
class InspectorMemrovaTab extends StatefulWidget {
  const InspectorMemrovaTab({super.key, required this.controller});

  final AgyController controller;

  @override
  State<InspectorMemrovaTab> createState() => _InspectorMemrovaTabState();
}

class _InspectorMemrovaTabState extends State<InspectorMemrovaTab> {
  _MemrovaInspectorSection _section = _MemrovaInspectorSection.context;
  final _searchCtrl = TextEditingController();
  final _handoffGoalCtrl = TextEditingController();
  final _handoffNextCtrl = TextEditingController();
  final _handoffDoneCtrl = TextEditingController();
  final _handoffPendingCtrl = TextEditingController();
  final _memoryBodyCtrl = TextEditingController();
  String _memoryKind = 'decision';
  bool _showHandoffForm = false;
  bool _showMemoryForm = false;
  bool _copiedContext = false;
  Timer? _copiedTimer;

  AgyController get _ctrl => widget.controller;
  MemrovaController get _memrova => _ctrl.memrova;

  @override
  void initState() {
    super.initState();
    if (_memrova.isConfigured && _memrova.contextPacket == null) {
      unawaited(_memrova.refreshInspector());
    }
  }

  @override
  void dispose() {
    _copiedTimer?.cancel();
    _searchCtrl.dispose();
    _handoffGoalCtrl.dispose();
    _handoffNextCtrl.dispose();
    _handoffDoneCtrl.dispose();
    _handoffPendingCtrl.dispose();
    _memoryBodyCtrl.dispose();
    super.dispose();
  }

  Future<void> _copyContext(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    _copiedTimer?.cancel();
    setState(() => _copiedContext = true);
    _copiedTimer = Timer(const Duration(milliseconds: 1600), () {
      if (mounted) setState(() => _copiedContext = false);
    });
  }

  void _insertIntoDraft(String text) {
    final cid = _ctrl.activeCascadeId;
    final current = _ctrl.getDraftText(cid);
    final next = current.trim().isEmpty ? text : '$current\n\n$text';
    _ctrl.setDraftText(cid, next);
  }

  Future<void> _submitHandoff() async {
    List<String> splitLines(String raw) => raw
        .split('\n')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    final ok = await _memrova.saveHandoff(
      goal: _handoffGoalCtrl.text,
      nextStep: _handoffNextCtrl.text,
      done: splitLines(_handoffDoneCtrl.text),
      pending: splitLines(_handoffPendingCtrl.text),
    );
    if (ok && mounted) {
      _handoffGoalCtrl.clear();
      _handoffNextCtrl.clear();
      _handoffDoneCtrl.clear();
      _handoffPendingCtrl.clear();
      setState(() => _showHandoffForm = false);
    }
  }

  Future<void> _submitMemory() async {
    final ok = await _memrova.saveMemoryNote(
      kind: _memoryKind,
      body: _memoryBodyCtrl.text,
    );
    if (ok && mounted) {
      _memoryBodyCtrl.clear();
      setState(() => _showMemoryForm = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([_ctrl.settingsChanges, _memrova]),
      builder: (context, _) => _buildBody(context),
    );
  }

  Widget _buildBody(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final m = _memrova;

    if (!m.isConfigured) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 320),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Symbols.neurology_rounded,
                  size: 32,
                  color: scheme.onSurfaceVariant,
                ),
                const SizedBox(height: 12),
                Text(
                  context.tr('Memrova is not paired yet'),
                  textAlign: TextAlign.center,
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  context.tr(
                    'Open Settings → Memrova to enter your server URL and claim a pairing code.',
                  ),
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
          child: Row(
            spacing: 8,
            children: [
              Expanded(
                child: Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    _metaPill(context, m.activeStream, monospace: true),
                    _metaPill(context, m.detectedBranch, icon: Symbols.fork_right_rounded),
                  ],
                ),
              ),
              IconButton(
                tooltip: context.tr('Sync now'),
                onPressed: m.syncing
                    ? null
                    : () => unawaited(m.syncActiveConversationNow()),
                icon: m.syncing
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          padding: EdgeInsets.zero,
                        ),
                      )
                    : const Icon(Symbols.sync_rounded, size: 17),
              ),
              IconButton(
                tooltip: context.tr('Refresh'),
                onPressed: m.loadingInspector
                    ? null
                    : () => unawaited(m.refreshInspector()),
                icon: const Icon(Symbols.refresh_rounded, size: 17),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: ExpressiveSlidingToggle<_MemrovaInspectorSection>(
            options: [
              ExpressiveToggleOption(
                value: _MemrovaInspectorSection.context,
                label: context.tr('Context'),
              ),
              ExpressiveToggleOption(
                value: _MemrovaInspectorSection.handoffs,
                label: context.tr('Handoffs'),
              ),
              ExpressiveToggleOption(
                value: _MemrovaInspectorSection.search,
                label: context.tr('Search'),
              ),
            ],
            selected: _section,
            onSelected: (next) {
              setState(() => _section = next);
            },
          ),
        ),
        if (m.lastError != null && m.lastError!.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: scheme.errorContainer,
                borderRadius: ExpressiveShape.radius(ExpressiveShape.small),
              ),
              child: Text(
                m.lastError!,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onErrorContainer,
                ),
              ),
            ),
          ),
        const SizedBox(height: 8),
        Expanded(
          child: ExpressiveFadeSlideSwitcher(
            duration: ExpressiveMotion.durationFast,
            slideOffset: const Offset(0, 0.014),
            child: KeyedSubtree(
              key: ValueKey(_section),
              child: switch (_section) {
                _MemrovaInspectorSection.context => _buildContextSection(
                  context,
                ),
                _MemrovaInspectorSection.handoffs => _buildHandoffsSection(
                  context,
                ),
                _MemrovaInspectorSection.search => _buildSearchSection(context),
              },
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildContextSection(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final m = _memrova;
    final packet = m.contextPacket;

    if (m.loadingInspector && packet == null) {
      return const Center(
        child: SizedBox(
          width: 24,
          height: 24,
          child: CircularProgressIndicator(
            strokeWidth: 2.5,
            padding: EdgeInsets.zero,
          ),
        ),
      );
    }
    if (packet == null) {
      return Center(
        child: FilledButton.tonalIcon(
          onPressed: () => unawaited(m.refreshInspector()),
          icon: const Icon(Symbols.refresh_rounded, size: 16),
          label: Text(context.tr('Load branch context')),
        ),
      );
    }

    return ListView(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 16),
      children: [
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            _metaPill(context, '${context.tr('State')}: ${packet.state}'),
            _metaPill(context, '${context.tr('Mode')}: ${packet.mode}'),
            _metaPill(
              context,
              '~${packet.estimatedTokens} / ${packet.budget} tok',
              monospace: true,
            ),
          ],
        ),
        if (packet.warnings.isNotEmpty) ...[
          const SizedBox(height: 10),
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: scheme.tertiaryContainer,
              borderRadius: ExpressiveShape.radius(ExpressiveShape.small),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 4,
              children: [
                for (final w in packet.warnings)
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 6,
                    children: [
                      Icon(
                        Symbols.warning_amber_rounded,
                        size: 15,
                        color: scheme.onTertiaryContainer,
                      ),
                      Expanded(
                        child: Text(
                          w,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onTertiaryContainer,
                          ),
                        ),
                      ),
                    ],
                  ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 10),
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            FilledButton.tonalIcon(
              onPressed: packet.text.trim().isEmpty
                  ? null
                  : () => unawaited(_copyContext(packet.text)),
              icon: Icon(
                _copiedContext
                    ? Symbols.check_rounded
                    : Symbols.content_copy_rounded,
                size: 15,
              ),
              label: Text(
                _copiedContext
                    ? context.tr('Copied')
                    : context.tr('Copy context'),
              ),
            ),
            OutlinedButton.icon(
              onPressed: packet.text.trim().isEmpty
                  ? null
                  : () => _insertIntoDraft(packet.text),
              icon: const Icon(Symbols.add_comment_rounded, size: 15),
              label: Text(context.tr('Insert into chat')),
            ),
          ],
        ),
        const SizedBox(height: 12),
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerLow,
            borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
            border: Border.all(
              color: scheme.outlineVariant.withValues(alpha: 0.4),
            ),
          ),
          child: SelectableText(
            packet.text.trim().isEmpty
                ? context.tr('No saved context for this branch yet.')
                : packet.text,
            style: theme.textTheme.bodySmall?.copyWith(
              fontFamily: kCodeFontFamily,
              height: 1.45,
            ),
          ),
        ),
        if (packet.included.isNotEmpty) ...[
          const SizedBox(height: 12),
          Text(
            context.tr('Included sources ({0})', [packet.included.length]),
            style: theme.textTheme.labelMedium?.copyWith(
              color: scheme.onSurfaceVariant,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 6),
          for (final item in packet.included)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Text(
                '${item.entityId} (r${item.revision}) · ${item.reason}',
                style: theme.textTheme.bodySmall?.copyWith(
                  fontFamily: kCodeFontFamily,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
        ],
      ],
    );
  }

  Widget _buildHandoffsSection(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final m = _memrova;

    return ListView(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 16),
      children: [
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          runSpacing: 6,
          children: [
            Text(
              context.tr('Branch handoffs ({0})', [m.handoffs.length]),
              style: theme.textTheme.labelLarge?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
            FilledButton.tonalIcon(
              key: const ValueKey('memrova_toggle_handoff_form'),
              onPressed: () =>
                  setState(() => _showHandoffForm = !_showHandoffForm),
              icon: Icon(
                _showHandoffForm ? Symbols.close_rounded : Symbols.add_rounded,
                size: 16,
              ),
              label: Text(
                _showHandoffForm
                    ? context.tr('Cancel')
                    : context.tr('Save handoff'),
              ),
            ),
          ],
        ),
        if (_showHandoffForm) ...[
          const SizedBox(height: 10),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerLow,
              borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
              border: Border.all(
                color: scheme.outlineVariant.withValues(alpha: 0.45),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 8,
              children: [
                TextField(
                  key: const ValueKey('memrova_handoff_goal_field'),
                  controller: _handoffGoalCtrl,
                  decoration: InputDecoration(
                    labelText: context.tr('Goal'),
                    isDense: true,
                  ),
                ),
                TextField(
                  key: const ValueKey('memrova_handoff_next_field'),
                  controller: _handoffNextCtrl,
                  decoration: InputDecoration(
                    labelText: context.tr('Next step'),
                    isDense: true,
                  ),
                ),
                TextField(
                  controller: _handoffDoneCtrl,
                  maxLines: 2,
                  decoration: InputDecoration(
                    labelText: context.tr('Completed items (one per line)'),
                    isDense: true,
                  ),
                ),
                TextField(
                  controller: _handoffPendingCtrl,
                  maxLines: 2,
                  decoration: InputDecoration(
                    labelText: context.tr('Pending items (one per line)'),
                    isDense: true,
                  ),
                ),
                Align(
                  alignment: Alignment.centerRight,
                  child: FilledButton(
                    key: const ValueKey('memrova_handoff_submit_btn'),
                    onPressed: m.savingHandoff
                        ? null
                        : () => unawaited(_submitHandoff()),
                    child: m.savingHandoff
                        ? const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              padding: EdgeInsets.zero,
                            ),
                          )
                        : Text(context.tr('Save')),
                  ),
                ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 10),
        if (m.handoffs.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 24),
            child: Text(
              context.tr('No handoffs recorded for this branch yet.'),
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          )
        else
          for (final h in m.handoffs)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerLow,
                  borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
                  border: Border.all(
                    color: scheme.outlineVariant.withValues(alpha: 0.4),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 6,
                  children: [
                    Row(
                      spacing: 8,
                      children: [
                        Expanded(
                          child: Text(
                            h.goal,
                            style: theme.textTheme.bodyMedium?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        _metaPill(
                          context,
                          h.lifecycle ?? 'r${h.revision}',
                          monospace: true,
                        ),
                      ],
                    ),
                    Text(
                      '${context.tr('Next step')}: ${h.next}',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurface,
                      ),
                    ),
                    if (h.done.isNotEmpty)
                      Text(
                        '${context.tr('Done')}: ${h.done.join(' · ')}',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    if (h.pending.isNotEmpty)
                      Text(
                        '${context.tr('Pending')}: ${h.pending.join(' · ')}',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    if (h.dirtyPaths.isNotEmpty)
                      Text(
                        '${context.tr('Modified files')}: ${h.dirtyPaths.join(', ')}',
                        style: theme.textTheme.bodySmall?.copyWith(
                          fontFamily: kCodeFontFamily,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                  ],
                ),
              ),
            ),
      ],
    );
  }

  Widget _buildSearchSection(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final m = _memrova;
    final res = m.searchResult;

    return ListView(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 16),
      children: [
        Row(
          spacing: 8,
          children: [
            Expanded(
              child: TextField(
                key: const ValueKey('memrova_search_field'),
                controller: _searchCtrl,
                decoration: InputDecoration(
                  hintText: context.tr('Search project memory and chats…'),
                  prefixIcon: const Icon(Symbols.search_rounded, size: 18),
                  isDense: true,
                ),
                onSubmitted: (q) => unawaited(m.searchMemory(q)),
              ),
            ),
            FilledButton.tonal(
              key: const ValueKey('memrova_search_btn'),
              onPressed: m.searching
                  ? null
                  : () => unawaited(m.searchMemory(_searchCtrl.text)),
              child: m.searching
                  ? const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        padding: EdgeInsets.zero,
                      ),
                    )
                  : Text(context.tr('Search')),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            onPressed: () =>
                setState(() => _showMemoryForm = !_showMemoryForm),
            icon: Icon(
              _showMemoryForm ? Symbols.close_rounded : Symbols.add_rounded,
              size: 16,
            ),
            label: Text(
              _showMemoryForm
                  ? context.tr('Cancel')
                  : context.tr('Remember decision / fact'),
            ),
          ),
        ),
        if (_showMemoryForm) ...[
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerLow,
              borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
              border: Border.all(
                color: scheme.outlineVariant.withValues(alpha: 0.45),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 8,
              children: [
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final kind in const [
                      'decision',
                      'architecture',
                      'fact',
                      'solution',
                      'mistake',
                    ])
                      ChoiceChip(
                        label: Text(kind),
                        selected: _memoryKind == kind,
                        onSelected: (_) => setState(() => _memoryKind = kind),
                      ),
                  ],
                ),
                TextField(
                  controller: _memoryBodyCtrl,
                  maxLines: 3,
                  decoration: InputDecoration(
                    labelText: context.tr('Memory note'),
                    isDense: true,
                  ),
                ),
                Align(
                  alignment: Alignment.centerRight,
                  child: FilledButton(
                    onPressed: m.savingMemory
                        ? null
                        : () => unawaited(_submitMemory()),
                    child: Text(context.tr('Save')),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
        ],
        if (res != null) ...[
          const SizedBox(height: 4),
          _metaPill(
            context,
            '${context.tr('Mode')}: ${res.mode} · ${res.memories.length} memories · ${res.messages.length} messages',
            monospace: true,
          ),
          const SizedBox(height: 10),
          for (final hit in res.memories)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerLow,
                  borderRadius: ExpressiveShape.radius(ExpressiveShape.small),
                  border: Border.all(
                    color: scheme.outlineVariant.withValues(alpha: 0.35),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 4,
                  children: [
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        _metaPill(context, hit.kind),
                        _metaPill(context, hit.status),
                        Text(
                          'r${hit.revision}',
                          style: theme.textTheme.labelSmall?.copyWith(
                            fontFamily: kCodeFontFamily,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                    SelectableText(
                      hit.body,
                      style: theme.textTheme.bodySmall,
                    ),
                    if (hit.reasons.isNotEmpty)
                      Text(
                        hit.reasons.join(' · '),
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          for (final msg in res.messages)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerLowest,
                  borderRadius: ExpressiveShape.radius(ExpressiveShape.small),
                  border: Border.all(
                    color: scheme.outlineVariant.withValues(alpha: 0.3),
                  ),
                ),
                child: SelectableText(
                  msg.redactedText,
                  maxLines: 5,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
        ],
      ],
    );
  }

  Widget _metaPill(
    BuildContext context,
    String text, {
    IconData? icon,
    bool monospace = false,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: ExpressiveShape.radius(ExpressiveShape.full),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 4,
        children: [
          if (icon != null)
            Icon(icon, size: 12, color: scheme.onSurfaceVariant),
          Flexible(
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                fontFamily: monospace ? kCodeFontFamily : null,
                color: scheme.onSurfaceVariant,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
