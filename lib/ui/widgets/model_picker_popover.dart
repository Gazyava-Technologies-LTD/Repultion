import 'dart:async';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import '../../l10n/strings.dart';
import '../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models.dart';
import 'agy_animated_size.dart';
import 'popover_motion.dart';

/// Antigravity 2.0 grouped model picker bound to its trigger button via
/// [OverlayPortal] so it stays in the window when the trigger moves.
/// Usage opens beside the model list when there is room.
class ModelPickerButton extends StatefulWidget {
  const ModelPickerButton({
    super.key,
    this.compact = false,
    required this.models,
    required this.selected,
    required this.quotaGroups,
    this.planName = '',
    required this.onSelected,
    this.onRefreshQuota,
    this.refreshingQuota = false,
    this.emptyLabel = 'Loading models…',
    this.onEmptyTap,
    this.modelModes = const [],
    this.activeModelModeId,
    this.onSelectModelMode,
    this.lockReason,
    this.lockedModelLabel,
    this.orchestratorExecutor,
    this.onSelectOrchestratorExecutor,
    this.showBestOfNToggle = false,
    this.bestOfNEnabled = false,
    this.bestOfNModels = const [],
    this.onToggleBestOfN,
    this.onToggleBestOfNModel,
  });

  final List<ModelOption> models;
  final ModelOption? selected;
  final List<QuotaSummaryGroup> quotaGroups;
  final String planName;
  final ValueChanged<ModelOption> onSelected;
  final VoidCallback? onRefreshQuota;
  final bool refreshingQuota;
  final String emptyLabel;
  final VoidCallback? onEmptyTap;
  final List<ModelModeOption> modelModes;
  final String? activeModelModeId;
  final ValueChanged<ModelModeOption>? onSelectModelMode;
  final String? lockReason;
  final String? lockedModelLabel;
  final ModelOption? orchestratorExecutor;
  final ValueChanged<ModelOption?>? onSelectOrchestratorExecutor;
  final bool showBestOfNToggle;
  final bool bestOfNEnabled;
  final List<ModelOption> bestOfNModels;
  final ValueChanged<bool>? onToggleBestOfN;
  final ValueChanged<ModelOption>? onToggleBestOfNModel;

  final bool compact;

  @override
  State<ModelPickerButton> createState() => _ModelPickerButtonState();
}

class _ModelPickerButtonState extends State<ModelPickerButton> {
  final OverlayPortalController _portalCtrl = OverlayPortalController();

  String? _expandedFamily;
  bool _usageFlyoutOpen = false;
  bool _usageFlyoutPinned = false;
  bool _hoveringUsageTrigger = false;
  bool _hoveringUsageCard = false;
  Timer? _usageHideTimer;
  DateTime? _lastQuotaRefreshAt;

  @override
  void dispose() {
    _usageHideTimer?.cancel();
    super.dispose();
  }

  void _triggerUsageRefreshIfStale() {
    final cb = widget.onRefreshQuota;
    if (cb == null) return;
    final now = DateTime.now();
    if (_lastQuotaRefreshAt != null &&
        now.difference(_lastQuotaRefreshAt!) < const Duration(seconds: 2)) {
      return;
    }
    _lastQuotaRefreshAt = now;
    cb();
  }

  void _openUsageFlyout({bool refresh = false}) {
    _usageHideTimer?.cancel();
    if (refresh) {
      _triggerUsageRefreshIfStale();
    }
    if (!_usageFlyoutOpen) {
      setState(() => _usageFlyoutOpen = true);
    }
  }

  void _scheduleCloseUsageFlyout() {
    _usageHideTimer?.cancel();
    _usageHideTimer = Timer(const Duration(milliseconds: 180), () {
      if (!mounted) return;
      if (!_usageFlyoutPinned &&
          !_hoveringUsageTrigger &&
          !_hoveringUsageCard &&
          _usageFlyoutOpen) {
        setState(() => _usageFlyoutOpen = false);
      }
    });
  }

  void _closeUsageFlyoutNow() {
    _usageHideTimer?.cancel();
    _usageFlyoutPinned = false;
    _hoveringUsageTrigger = false;
    _hoveringUsageCard = false;
    if (_usageFlyoutOpen) {
      setState(() => _usageFlyoutOpen = false);
    }
  }

  bool get _isLocked =>
      widget.lockReason != null && widget.lockReason!.trim().isNotEmpty;

  void _togglePopover() {
    if (_isLocked) return;
    if (widget.models.isEmpty && !_portalCtrl.isShowing) return;
    if (_portalCtrl.isShowing) {
      _closePopover();
    } else {
      _usageHideTimer?.cancel();
      setState(() {
        _expandedFamily = widget.selected?.familyName;
        _usageFlyoutOpen = false;
        _usageFlyoutPinned = false;
        _hoveringUsageTrigger = false;
        _hoveringUsageCard = false;
      });
      _portalCtrl.show();
    }
  }

  void _closePopover() {
    _usageHideTimer?.cancel();
    _usageFlyoutPinned = false;
    _hoveringUsageTrigger = false;
    _hoveringUsageCard = false;
    final wasShowing = _portalCtrl.isShowing;
    if (wasShowing) {
      _portalCtrl.hide();
    }
    if (_usageFlyoutOpen || wasShowing) {
      setState(() => _usageFlyoutOpen = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final sel = widget.selected;
    final locked = _isLocked;
    final lockedLabel = widget.lockedModelLabel?.trim() ?? '';
    final bestOfNActive = !locked && widget.bestOfNEnabled;
    final family = bestOfNActive
        ? context.tr('Best of N ({0})', [widget.bestOfNModels.length])
        : (locked && lockedLabel.isNotEmpty
              ? lockedLabel
              : (sel?.familyName ?? context.tr(widget.emptyLabel)));
    final variant = (bestOfNActive || (locked && lockedLabel.isNotEmpty))
        ? ''
        : (sel?.variantLabel ?? '');
    final tooltipText = locked
        ? widget.lockReason!.trim()
        : (bestOfNActive
              ? widget.bestOfNModels.map((m) => m.label).join(' · ')
              : (sel?.label ?? family));

    Widget trigger = Material(
      color: _portalCtrl.isShowing
          ? scheme.surfaceContainerHigh
          : Colors.transparent,
      borderRadius: ExpressiveShape.radius(ExpressiveShape.full),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: locked
            ? null
            : ((widget.models.isEmpty && !_portalCtrl.isShowing)
                  ? (widget.onEmptyTap ?? widget.onRefreshQuota)
                  : _togglePopover),
        child: widget.compact
            ? Tooltip(
                message: tooltipText,
                child: SizedBox.square(
                  dimension: 32,
                  child: Center(
                    child: locked
                        ? Icon(
                            Symbols.lock_rounded,
                            size: 15,
                            color: scheme.onSurfaceVariant,
                          )
                        : (sel == null
                              ? Icon(
                                  Symbols.auto_awesome_rounded,
                                  size: 16,
                                  color: scheme.primary,
                                )
                              : ModelProviderGlyph(
                                  familyName: sel.familyName,
                                  provider: sel.provider,
                                  size: 16,
                                )),
                  ),
                ),
              )
            : Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (bestOfNActive) ...[
                      Icon(
                        Symbols.compare_arrows_rounded,
                        size: 16,
                        color: scheme.primary,
                      ),
                      const SizedBox(width: 6),
                    ] else if (sel != null) ...[
                      ModelProviderGlyph(
                        familyName: sel.familyName,
                        provider: sel.provider,
                        size: 16,
                      ),
                      const SizedBox(width: 7),
                    ] else ...[
                      Icon(
                        Symbols.auto_awesome_rounded,
                        size: 15,
                        color: scheme.primary,
                      ),
                      const SizedBox(width: 6),
                    ],
                    Flexible(
                      flex: 2,
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 160),
                        child: Text(
                          family,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.labelMedium
                              ?.copyWith(
                                fontWeight: FontWeight.w600,
                                color: locked
                                    ? scheme.onSurfaceVariant
                                    : scheme.onSurface,
                              ),
                        ),
                      ),
                    ),
                    if (variant.isNotEmpty) ...[
                      const SizedBox(width: 5),
                      Flexible(
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 76),
                          child: Text(
                            variant,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.labelMedium
                                ?.copyWith(color: scheme.onSurfaceVariant),
                          ),
                        ),
                      ),
                    ],
                    const SizedBox(width: 2),
                    Icon(
                      locked
                          ? Symbols.lock_rounded
                          : (_portalCtrl.isShowing
                                ? Symbols.keyboard_arrow_up_rounded
                                : Symbols.keyboard_arrow_down_rounded),
                      size: locked ? 14 : 16,
                      color: scheme.onSurfaceVariant,
                    ),
                  ],
                ),
              ),
      ),
    );

    if (locked && !widget.compact) {
      trigger = Tooltip(message: tooltipText, child: trigger);
    }

    return OverlayPortal.overlayChildLayoutBuilder(
      controller: _portalCtrl,
      overlayChildBuilder: (context, layoutInfo) => PopoverFocus(
        onDismiss: _closePopover,
        child: _buildOverlay(context, layoutInfo),
      ),
      child: trigger,
    );
  }

  Widget _buildOverlay(
    BuildContext context,
    OverlayChildLayoutInfo layoutInfo,
  ) {
    final groups = ModelFamilyGroup.fromModels(widget.models);
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final anchor = MatrixUtils.transformRect(
      layoutInfo.childPaintTransform,
      Offset.zero & layoutInfo.childSize,
    );
    final overlayWidth = layoutInfo.overlaySize.width;
    final opensLeft = anchor.center.dx > overlayWidth / 2;
    final menuOrigin = opensLeft ? Alignment.bottomRight : Alignment.bottomLeft;

    return Stack(
      children: [
        // Dismiss barrier
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            onTap: _closePopover,
          ),
        ),
        AnchoredPopover(
          layoutInfo: layoutInfo,
          alignRight: opensLeft,
          child: LayoutBuilder(
            builder: (context, constraints) {
              const idealMenuWidth = 296.0;
              const minMenuWidth = 220.0;
              const gap = 8.0;
              final availableWidth = constraints.maxWidth;
              final inset = (overlayWidth - availableWidth) / 2;
              final splitWidth = math.min(
                availableWidth,
                (opensLeft ? anchor.right : overlayWidth - anchor.left) - inset,
              );
              final minUsageWidth =
                  148 + MediaQuery.textScalerOf(context).scale(64);
              final split = splitWidth >= minMenuWidth + gap + minUsageWidth;
              final menuWidth = math.min(
                idealMenuWidth,
                split ? splitWidth - gap - minUsageWidth : availableWidth,
              );
              final usageWidth = split
                  ? math.min(
                      math.max(248.0, minUsageWidth),
                      splitWidth - gap - menuWidth,
                    )
                  : menuWidth;
              final opensAbove = AnchoredPopover.opensAboveOf(context);
              final origin = Alignment(menuOrigin.x, opensAbove ? 1 : -1);
              final modelList = _buildModelMenuCard(
                context,
                groups,
                width: menuWidth,
                split: split,
                usageOpensLeft: split && opensLeft,
              );
              final usage = _usageFlyoutOpen
                  ? MouseRegion(
                      key: const ValueKey('usage_flyout'),
                      onEnter: (_) {
                        _hoveringUsageCard = true;
                        _usageHideTimer?.cancel();
                      },
                      onExit: (_) {
                        _hoveringUsageCard = false;
                        _scheduleCloseUsageFlyout();
                      },
                      child: Padding(
                        padding: EdgeInsets.only(
                          left: split && !opensLeft ? gap : 0,
                          right: split && opensLeft ? gap : 0,
                        ),
                        child: _buildUsageFlyoutCard(
                          context,
                          groups,
                          width: usageWidth,
                          onBack: split ? null : _closeUsageFlyoutNow,
                        ),
                      ),
                    )
                  : null;
              final transition = AnimatedSwitcher(
                duration: reduceMotion
                    ? Duration.zero
                    : ExpressiveMotion.durationFast,
                switchInCurve: ExpressiveMotion.emphasizedDecelerate,
                switchOutCurve: ExpressiveMotion.emphasizedAccelerate,
                layoutBuilder: (current, previous) => Stack(
                  alignment: origin,
                  children: [
                    for (final child in previous)
                      ExcludeFocus(
                        child: ExcludeSemantics(
                          child: IgnorePointer(child: child),
                        ),
                      ),
                    ?current,
                  ],
                ),
                transitionBuilder: (child, anim) => FadeTransition(
                  opacity: anim,
                  child: ScaleTransition(
                    scale: anim.drive(Tween<double>(begin: 0.96, end: 1)),
                    alignment: origin,
                    child: child,
                  ),
                ),
                child:
                    usage ??
                    (split
                        ? const SizedBox.shrink(key: ValueKey('usage_empty'))
                        : KeyedSubtree(
                            key: const ValueKey('model_list'),
                            child: modelList,
                          )),
              );
              if (!split) {
                return PopoverMotion(alignment: menuOrigin, child: transition);
              }
              final menu = PopoverMotion(
                key: const ValueKey('model_card'),
                alignment: menuOrigin,
                child: modelList,
              );
              final flyout = Flexible(
                key: const ValueKey('usage_card'),
                child: transition,
              );
              return Row(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: opensAbove
                    ? CrossAxisAlignment.end
                    : CrossAxisAlignment.start,
                children: opensLeft ? [flyout, menu] : [menu, flyout],
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _buildModelMenuCard(
    BuildContext context,
    List<ModelFamilyGroup> groups, {
    required double width,
    required bool split,
    required bool usageOpensLeft,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return ConstrainedBox(
      constraints: BoxConstraints(
        minWidth: width,
        maxWidth: width,
        maxHeight: 410,
      ),
      child: Material(
        color: scheme.surfaceContainerHigh,
        elevation: 6,
        shadowColor: scheme.shadow,
        borderRadius: ExpressiveShape.radius(ExpressiveShape.large),
        clipBehavior: Clip.antiAlias,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final scrollTogether =
                constraints.maxHeight <
                90 + MediaQuery.textScalerOf(context).scale(52);
            final heading = Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 6, 2),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      context.tr('Model'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.titleSmall?.copyWith(
                        color: scheme.onSurface,
                      ),
                    ),
                  ),
                  if (widget.onRefreshQuota != null)
                    IconButton(
                      tooltip: context.tr('Refresh models & quota'),
                      onPressed: widget.onRefreshQuota,
                      iconSize: 16,
                      icon: const Icon(Symbols.refresh_rounded),
                    ),
                ],
              ),
            );
            final options = Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if ((widget.showBestOfNToggle || widget.bestOfNEnabled) &&
                      widget.onToggleBestOfN != null &&
                      widget.models.where((m) => !m.disabled).length >= 2) ...[
                    _buildBestOfNToggleRow(context),
                    Divider(
                      height: 10,
                      color: scheme.outlineVariant.withValues(alpha: 0.4),
                    ),
                  ],
                  if (!widget.bestOfNEnabled &&
                      widget.modelModes.isNotEmpty &&
                      widget.onSelectModelMode != null) ...[
                    _buildModelModesBar(context),
                    Divider(
                      height: 10,
                      color: scheme.outlineVariant.withValues(alpha: 0.4),
                    ),
                  ],
                  for (final group in groups) _buildFamilyRow(context, group),
                  if (!widget.bestOfNEnabled &&
                      widget.selected?.isOrchestrator == true &&
                      widget.onSelectOrchestratorExecutor != null) ...[
                    Divider(
                      height: 12,
                      color: scheme.outlineVariant.withValues(alpha: 0.4),
                    ),
                    _buildOrchestratorExecutorPicker(context),
                  ],
                ],
              ),
            );
            final content = Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                heading,
                if (scrollTogether)
                  options
                else
                  Flexible(child: SingleChildScrollView(child: options)),
                _ModelUsageTrigger(
                  open: _usageFlyoutOpen,
                  opensLeft: usageOpensLeft,
                  onEnter: split
                      ? () {
                          _hoveringUsageTrigger = true;
                          _openUsageFlyout(refresh: true);
                        }
                      : null,
                  onExit: split
                      ? () {
                          _hoveringUsageTrigger = false;
                          _scheduleCloseUsageFlyout();
                        }
                      : null,
                  onTap: () {
                    if (_usageFlyoutPinned) {
                      _closeUsageFlyoutNow();
                    } else {
                      _usageFlyoutPinned = true;
                      _openUsageFlyout(refresh: true);
                    }
                  },
                ),
                if (widget.planName.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 2, 12, 6),
                    child: Text(
                      widget.planName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
              ],
            );
            return scrollTogether
                ? SingleChildScrollView(child: content)
                : content;
          },
        ),
      ),
    );
  }

  Widget _buildBestOfNToggleRow(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final enabled = widget.bestOfNEnabled;
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 2, 4, 2),
      child: Material(
        color: enabled
            ? scheme.secondaryContainer.withValues(alpha: 0.65)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(8),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: const ValueKey('best_of_n_toggle'),
          onTap: () => widget.onToggleBestOfN?.call(!enabled),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
            child: Row(
              children: [
                Icon(
                  Symbols.compare_arrows_rounded,
                  size: 15,
                  color: enabled
                      ? scheme.onSecondaryContainer
                      : scheme.onSurfaceVariant,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Tooltip(
                    message: context.tr('Compare responses from multiple models'),
                    child: Text(
                      enabled
                          ? context.tr('Best of N ({0})', [
                              widget.bestOfNModels.length,
                            ])
                          : context.tr('Best of N'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.labelMedium?.copyWith(
                        color: enabled
                            ? scheme.onSecondaryContainer
                            : scheme.onSurface,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
                Icon(
                  enabled
                      ? Symbols.check_circle_rounded
                      : Symbols.radio_button_unchecked_rounded,
                  size: 16,
                  color: enabled ? scheme.primary : scheme.onSurfaceVariant,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildModelModesBar(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return Padding(
      key: const ValueKey('model_modes_bar'),
      padding: const EdgeInsets.fromLTRB(4, 2, 4, 4),
      child: Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          for (final mode in widget.modelModes)
            () {
              final active = widget.activeModelModeId == mode.id;
              final chip = Material(
                color: active
                    ? scheme.secondaryContainer
                    : scheme.surfaceContainerHighest.withValues(alpha: 0.65),
                shape: const StadiumBorder(),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  key: ValueKey('model_mode_${mode.id}'),
                  onTap: () {
                    widget.onSelectModelMode?.call(mode);
                    _closePopover();
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 5,
                    ),
                    child: Text(
                      mode.displayName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.labelSmall?.copyWith(
                        color: active
                            ? scheme.onSecondaryContainer
                            : scheme.onSurface,
                        fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                      ),
                    ),
                  ),
                ),
              );
              return mode.description.isNotEmpty
                  ? Tooltip(message: mode.description, child: chip)
                  : chip;
            }(),
        ],
      ),
    );
  }

  Widget _buildOrchestratorExecutorPicker(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final candidates = widget.models
        .where((m) => !m.disabled && !m.isOrchestrator)
        .toList();
    if (candidates.isEmpty) return const SizedBox.shrink();
    final current = widget.orchestratorExecutor;
    return Padding(
      key: const ValueKey('orchestrator_executor_section'),
      padding: const EdgeInsets.fromLTRB(6, 2, 6, 4),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Tooltip(
            message: context.tr('Executor model for plan & execute orchestration'),
            child: Text(
              context.tr('Executor model'),
              style: textTheme.labelSmall?.copyWith(
                color: scheme.onSurfaceVariant,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 4,
            runSpacing: 4,
            children: [
              _executorChip(
                context,
                label: context.tr('Auto'),
                selected: current == null,
                onTap: () {
                  widget.onSelectOrchestratorExecutor?.call(null);
                  _closePopover();
                },
              ),
              for (final candidate in candidates.take(6))
                _executorChip(
                  context,
                  label: candidate.label,
                  selected: current?.id == candidate.id,
                  onTap: () {
                    widget.onSelectOrchestratorExecutor?.call(candidate);
                    _closePopover();
                  },
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _executorChip(
    BuildContext context, {
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: selected
          ? scheme.secondaryContainer
          : scheme.surfaceContainerHighest.withValues(alpha: 0.6),
      shape: const StadiumBorder(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
              color: selected
                  ? scheme.onSecondaryContainer
                  : scheme.onSurfaceVariant,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildFamilyRow(BuildContext context, ModelFamilyGroup group) {
    final scheme = Theme.of(context).colorScheme;
    final bestOfN = widget.bestOfNEnabled && widget.onToggleBestOfNModel != null;
    final bestOfNIds = bestOfN
        ? {for (final m in widget.bestOfNModels) m.id}
        : const <String>{};
    final isSelectedFamily = bestOfN
        ? group.variants.any((v) => bestOfNIds.contains(v.id))
        : widget.selected?.familyName == group.familyName;
    final isExpanded =
        _expandedFamily == group.familyName && group.variants.length > 1;
    final disabled =
        group.variants.length == 1 && group.variants.first.disabled;
    final activeVariant = bestOfN
        ? (group.variants
                  .where((v) => bestOfNIds.contains(v.id))
                  .firstOrNull ??
              group.defaultVariant)
        : (isSelectedFamily ? widget.selected! : group.defaultVariant);

    return MouseRegion(
      onEnter: (_) {
        if (_usageFlyoutOpen && !_usageFlyoutPinned && !_hoveringUsageCard) {
          _closeUsageFlyoutNow();
        }
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 1),
        child: Material(
          color: isSelectedFamily
              ? scheme.secondaryContainer
              : Colors.transparent,
          borderRadius: BorderRadius.circular(8),
          clipBehavior: Clip.antiAlias,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Semantics(
                button: true,
                enabled: !disabled,
                selected: isSelectedFamily,
                child: InkWell(
                  onTap: disabled
                      ? null
                      : () {
                          if (group.variants.length <= 1) {
                            if (bestOfN) {
                              widget.onToggleBestOfNModel!(group.variants.first);
                            } else {
                              _closePopover();
                              widget.onSelected(group.variants.first);
                            }
                          } else {
                            setState(() {
                              _expandedFamily =
                                  _expandedFamily == group.familyName
                                  ? null
                                  : group.familyName;
                            });
                          }
                        },
                  child: Opacity(
                    opacity: disabled ? 0.38 : 1,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 5,
                      ),
                      child: Row(
                        children: [
                          SizedBox(
                            width: 20,
                            child: Center(
                              child: ModelProviderGlyph(
                                familyName: group.familyName,
                                provider: group.provider,
                                size: 16.5,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: _ModelFamilyLabel(
                              group: group,
                              activeVariant: activeVariant,
                              selected: isSelectedFamily,
                            ),
                          ),
                          if (isSelectedFamily) ...[
                            Icon(
                              Symbols.check_rounded,
                              size: 16,
                              color: scheme.onSecondaryContainer,
                            ),
                            const SizedBox(width: 3),
                          ],
                          if (group.variants.length > 1)
                            AnimatedRotation(
                              turns: isExpanded ? 0.25 : 0.0,
                              duration: MediaQuery.disableAnimationsOf(context)
                                  ? Duration.zero
                                  : ExpressiveMotion.durationFast,
                              curve: ExpressiveMotion.emphasizedDecelerate,
                              child: Icon(
                                Symbols.chevron_right_rounded,
                                size: 15,
                                color: isSelectedFamily
                                    ? scheme.onSecondaryContainer
                                    : scheme.onSurfaceVariant,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              AgyAnimatedSize(
                duration: ExpressiveMotion.durationFast,
                curve: ExpressiveMotion.emphasizedDecelerate,
                alignment: Alignment.topCenter,
                child: isExpanded
                    ? Padding(
                        padding: const EdgeInsets.fromLTRB(34, 0, 8, 6),
                        child: Wrap(
                          spacing: 5,
                          runSpacing: 5,
                          children: [
                            for (final v in group.variants)
                              _effortPill(
                                context,
                                option: v,
                                selected: bestOfN
                                    ? bestOfNIds.contains(v.id)
                                    : widget.selected?.id == v.id,
                                onTap: v.disabled
                                    ? null
                                    : () {
                                        if (bestOfN) {
                                          widget.onToggleBestOfNModel!(v);
                                        } else {
                                          _closePopover();
                                          widget.onSelected(v);
                                        }
                                      },
                              ),
                          ],
                        ),
                      )
                    : const SizedBox.shrink(),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _effortPill(
    BuildContext context, {
    required ModelOption option,
    required bool selected,
    required VoidCallback? onTap,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final label = option.variantLabel.isNotEmpty
        ? option.variantLabel
        : option.label;
    return Material(
      color: selected
          ? scheme.primaryContainer
          : scheme.surfaceContainerHighest,
      borderRadius: BorderRadius.circular(6),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          child: Text(
            label,
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
              fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
              color: selected ? scheme.onPrimaryContainer : scheme.onSurface,
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildUsageFlyoutCard(
    BuildContext context,
    List<ModelFamilyGroup> fallbackGroups, {
    required double width,
    required VoidCallback? onBack,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final quotaGroups = widget.quotaGroups;
    final textTheme = Theme.of(context).textTheme;

    return ConstrainedBox(
      constraints: BoxConstraints(
        minWidth: width,
        maxWidth: width,
        maxHeight: 340,
      ),
      child: Material(
        color: scheme.surfaceContainerHigh,
        elevation: 6,
        shadowColor: scheme.shadow,
        borderRadius: ExpressiveShape.radius(ExpressiveShape.large),
        clipBehavior: Clip.antiAlias,
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(10),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  if (onBack != null)
                    IconButton(
                      onPressed: onBack,
                      icon: const Icon(Symbols.arrow_back_rounded),
                      tooltip: context.tr('Back to models'),
                    ),
                  Expanded(
                    child: Text(
                      context.tr('Usage'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.titleSmall?.copyWith(
                        color: scheme.onSurface,
                      ),
                    ),
                  ),
                  if (widget.refreshingQuota)
                    SizedBox.square(
                      dimension: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        padding: EdgeInsets.zero,
                        color: scheme.primary,
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              if (quotaGroups.isNotEmpty)
                for (var i = 0; i < quotaGroups.length; i++) ...[
                  if (i > 0) const SizedBox(height: 11),
                  Text(quotaGroups[i].displayName, style: textTheme.labelLarge),
                  const SizedBox(height: 6),
                  for (
                    var bi = 0;
                    bi < quotaGroups[i].buckets.length;
                    bi++
                  ) ...[
                    if (bi > 0) const SizedBox(height: 7),
                    _quotaBucketRow(context, quotaGroups[i].buckets[bi]),
                  ],
                ]
              else
                for (final g in fallbackGroups)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 7),
                    child: _fallbackQuotaRow(context, g),
                  ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _quotaBucketRow(BuildContext context, QuotaBucketInfo bucket) {
    final textTheme = Theme.of(context).textTheme;
    final scheme = Theme.of(context).colorScheme;
    final lang = context.uiLanguage;
    final now = clock.now();
    final absoluteLabel = formatQuotaResetAbsolute(
      bucket.resetTime,
      lang,
      now: now,
    );
    final relativeLabel = formatQuotaResetRelative(
      bucket.resetTime,
      lang,
      now: now,
    );
    final showSecondary =
        relativeLabel.isNotEmpty && relativeLabel != absoluteLabel;
    return _quotaRow(
      context,
      fraction: bucket.remainingFraction,
      label: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(context.tr(bucket.shortWindowLabel), style: textTheme.bodySmall),
          if (absoluteLabel.isNotEmpty)
            Tooltip(
              message: showSecondary ? relativeLabel : '',
              child: Text(
                absoluteLabel,
                style: textTheme.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          if (showSecondary)
            Text(
              relativeLabel,
              style: textTheme.labelSmall?.copyWith(
                color: scheme.onSurfaceVariant.withValues(alpha: 0.72),
              ),
            ),
        ],
      ),
    );
  }

  Widget _fallbackQuotaRow(BuildContext context, ModelFamilyGroup group) {
    final textTheme = Theme.of(context).textTheme;
    final scheme = Theme.of(context).colorScheme;
    final resetTime = group.parsedQuotaResetTime;
    final lang = context.uiLanguage;
    final now = clock.now();
    final absoluteLabel = formatQuotaResetAbsolute(resetTime, lang, now: now);
    final relativeLabel = formatQuotaResetRelative(resetTime, lang, now: now);
    final showSecondary =
        relativeLabel.isNotEmpty && relativeLabel != absoluteLabel;
    return _quotaRow(
      context,
      fraction: group.quotaRemainingFraction,
      label: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(group.familyName, style: textTheme.bodySmall),
          if (absoluteLabel.isNotEmpty)
            Tooltip(
              message: showSecondary ? relativeLabel : '',
              child: Text(
                absoluteLabel,
                style: textTheme.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          if (showSecondary)
            Text(
              relativeLabel,
              style: textTheme.labelSmall?.copyWith(
                color: scheme.onSurfaceVariant.withValues(alpha: 0.72),
              ),
            ),
        ],
      ),
    );
  }

  Widget _quotaRow(
    BuildContext context, {
    required double? fraction,
    required Widget label,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final hasFraction = fraction != null && fraction.isFinite;
    final pct = hasFraction ? (fraction * 100).round().clamp(0, 100) : null;
    final ringColor = hasFraction
        ? _quotaColor(context, fraction)
        : scheme.outlineVariant;
    final value = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(
          child: Text(
            hasFraction ? context.tr('{0}% left', [pct]) : '—',
            style: theme.textTheme.labelSmall?.copyWith(
              color: hasFraction && fraction < 0.12
                  ? scheme.error
                  : scheme.onSurfaceVariant,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
        const SizedBox(width: 8),
        SizedBox.square(
          dimension: 16,
          child: CircularProgressIndicator(
            value: hasFraction ? fraction.clamp(0.0, 1.0) : 0.0,
            strokeWidth: 2,
            strokeAlign: CircularProgressIndicator.strokeAlignInside,
            padding: EdgeInsets.zero,
            backgroundColor: scheme.surfaceContainerHighest,
            color: ringColor,
          ),
        ),
      ],
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        final narrow =
            constraints.maxWidth <
            130 * MediaQuery.textScalerOf(context).scale(1);
        return narrow
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [label, const SizedBox(height: 4), value],
              )
            : Row(
                children: [
                  Expanded(child: label),
                  const SizedBox(width: 8),
                  value,
                ],
              );
      },
    );
  }

  Color _quotaColor(BuildContext context, double fraction) {
    if (fraction < 0.12) return Theme.of(context).colorScheme.error;
    if (fraction < 0.30) return AgyStatusColors.warning(context);
    return AgyStatusColors.positive(context);
  }
}

class _ModelUsageTrigger extends StatelessWidget {
  const _ModelUsageTrigger({
    required this.open,
    required this.opensLeft,
    required this.onEnter,
    required this.onExit,
    required this.onTap,
  });

  final bool open;
  final bool opensLeft;
  final VoidCallback? onEnter;
  final VoidCallback? onExit;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(6, 3, 6, 6),
      child: MouseRegion(
        onEnter: (_) => onEnter?.call(),
        onExit: (_) => onExit?.call(),
        child: Material(
          color: open ? scheme.secondaryContainer : Colors.transparent,
          borderRadius: BorderRadius.circular(8),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
              child: Row(
                children: [
                  Icon(
                    Symbols.speed_rounded,
                    size: 15,
                    color: open
                        ? scheme.onSecondaryContainer
                        : scheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      context.tr('View Usage'),
                      style: Theme.of(context).textTheme.labelMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                        color: open
                            ? scheme.onSecondaryContainer
                            : scheme.onSurface,
                      ),
                    ),
                  ),
                  Icon(
                    opensLeft
                        ? Symbols.chevron_left_rounded
                        : Symbols.chevron_right_rounded,
                    size: 16,
                    color: open
                        ? scheme.onSecondaryContainer
                        : scheme.onSurfaceVariant,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ModelFamilyLabel extends StatelessWidget {
  const _ModelFamilyLabel({
    required this.group,
    required this.activeVariant,
    required this.selected,
  });

  final ModelFamilyGroup group;
  final ModelOption activeVariant;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final secondary = selected
        ? scheme.onSecondaryContainer
        : scheme.onSurfaceVariant;
    return Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 5,
      runSpacing: 2,
      children: [
        Text(
          group.familyName,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
            fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
            color: selected ? scheme.onSecondaryContainer : scheme.onSurface,
          ),
        ),
        if (activeVariant.variantLabel.isNotEmpty)
          Text(
            activeVariant.variantLabel,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.labelSmall
                ?.copyWith(color: secondary),
          ),
        if (group.tagTitle.isNotEmpty)
          Text(
            group.tagTitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.labelSmall
                ?.copyWith(fontWeight: FontWeight.w600, color: secondary),
          ),
        if (group.description.isNotEmpty)
          Tooltip(
            message: group.description,
            child: Icon(
              Symbols.info_rounded,
              size: 12.5,
              color: secondary,
            ),
          ),
      ],
    );
  }
}

/// Custom vector provider glyphs matching Antigravity 2.0 (Gemini 4-point star,
/// Claude terracotta starburst, Orchestrator icon).
class ModelProviderGlyph extends StatelessWidget {
  const ModelProviderGlyph({
    super.key,
    required this.familyName,
    required this.provider,
    this.size = 16,
  });

  final String familyName;
  final String provider;
  final double size;

  @override
  Widget build(BuildContext context) {
    final lower = familyName.toLowerCase();
    final prov = provider.toLowerCase();

    if (lower.contains('claude') || prov.contains('anthropic')) {
      return CustomPaint(
        size: Size.square(size * 0.94),
        painter: _ClaudeStarburstPainter(),
      );
    }
    if (lower.contains('gemini') || prov.contains('google')) {
      return CustomPaint(
        size: Size.square(size * 1.08),
        painter: _GeminiSparkPainter(),
      );
    }
    if (lower.contains('orchestrator')) {
      return Icon(
        Symbols.hub_rounded,
        size: size * 0.96,
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      );
    }
    return Icon(
      Symbols.auto_awesome_rounded,
      size: size,
      color: Theme.of(context).colorScheme.primary,
    );
  }
}

class _GeminiSparkPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final cx = w / 2;
    final cy = h / 2;
    final r = w * 0.50;
    // Official Google Gemini 4-point sparkle geometry (4 tangent quarter-arcs:
    // cubic control offset = 0.5523 * r from tip, i.e. 0.4477 * r from center).
    final c = r * 0.4477;

    final path = Path()
      ..moveTo(cx, cy - r)
      ..cubicTo(cx, cy - c, cx + c, cy, cx + r, cy)
      ..cubicTo(cx + c, cy, cx, cy + c, cx, cy + r)
      ..cubicTo(cx, cy + c, cx - c, cy, cx - r, cy)
      ..cubicTo(cx - c, cy, cx, cy - c, cx, cy - r)
      ..close();

    canvas.save();
    canvas.clipPath(path);

    // Official Google Gemini 4-color palette:
    // Vibrant Google Blue core & right point, with smooth radial blooms for
    // Red (top), Yellow (left), and Green (bottom).
    canvas.drawRect(
      Rect.fromLTWH(0, 0, w, h),
      Paint()
        ..color = const Color(0xFF3186FF)
        ..isAntiAlias = true,
    );

    void drawBloom(Offset center, double radius, Color color, double solidStop) {
      final paint = Paint()
        ..shader = RadialGradient(
          colors: [color, color, color.withValues(alpha: 0.0)],
          stops: [0.0, solidStop, 1.0],
        ).createShader(Rect.fromCircle(center: center, radius: radius))
        ..isAntiAlias = true;
      canvas.drawCircle(center, radius, paint);
    }

    // Bottom: Google Green
    drawBloom(Offset(cx, h), r * 0.98, const Color(0xFF34A853), 0.30);
    // Left: Google Yellow
    drawBloom(Offset(0, cy), r * 1.04, const Color(0xFFFBBC04), 0.32);
    // Top: Google Red
    drawBloom(Offset(cx, 0), r * 0.98, const Color(0xFFEA4335), 0.30);
    // Right & center-right: official Gemini Blue
    drawBloom(Offset(w, cy), r * 1.12, const Color(0xFF4285F4), 0.34);

    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

class _ClaudeStarburstPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final r = size.width * 0.46;
    const color = Color(0xFFD97757);
    final paint = Paint()
      ..color = color
      ..strokeWidth = size.width * 0.105
      ..strokeCap = StrokeCap.round;

    // 12 slightly varied rays + solid core matching official Claude sunburst weight
    const rays = 12;
    for (var i = 0; i < rays; i++) {
      final angle = (i * math.pi * 2) / rays - math.pi / 12;
      final len = i.isEven ? r : r * 0.84;
      final end = Offset(
        center.dx + math.cos(angle) * len,
        center.dy + math.sin(angle) * len,
      );
      canvas.drawLine(center, end, paint);
    }
    canvas.drawCircle(center, r * 0.28, Paint()..color = color);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
