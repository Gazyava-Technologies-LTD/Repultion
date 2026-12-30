import '../../l10n/strings.dart';
import '../design/design.dart';
import 'package:material_ui/material_ui.dart';

import 'popover_motion.dart';

const String kPresetRequestReview = 'AGENT_PERMISSION_PRESET_REQUEST_REVIEW';
const String kPresetAuto = 'AGENT_PERMISSION_PRESET_AUTO';
const String kPresetTurbo = 'AGENT_PERMISSION_PRESET_TURBO';

/// Antigravity 2.0 local permissions selector (`Request Review` / `Auto` / `Turbo`)
/// anchored to its composer pill within the nearest overlay.
class PermissionPickerButton extends StatefulWidget {
  const PermissionPickerButton({
    super.key,
    this.compact = false,
    required this.effectivePreset,
    required this.globalPreset,
    required this.onSelected,
  });

  final String effectivePreset;
  final String globalPreset;
  final ValueChanged<String> onSelected;

  final bool compact;

  @override
  State<PermissionPickerButton> createState() => _PermissionPickerButtonState();
}

class _PermissionPickerButtonState extends State<PermissionPickerButton> {
  final OverlayPortalController _portalCtrl = OverlayPortalController();

  void _toggle() {
    if (_portalCtrl.isShowing) {
      _portalCtrl.hide();
    } else {
      _portalCtrl.show();
    }
    setState(() {});
  }

  void _close() {
    if (_portalCtrl.isShowing) {
      _portalCtrl.hide();
      setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final meta = _metaFor(widget.effectivePreset);

    return OverlayPortal.overlayChildLayoutBuilder(
      controller: _portalCtrl,
      overlayChildBuilder: (context, layoutInfo) => PopoverFocus(
        onDismiss: _close,
        child: _buildOverlay(context, layoutInfo),
      ),
      child: Material(
        color: _portalCtrl.isShowing
            ? scheme.surfaceContainerHigh
            : Colors.transparent,
        borderRadius: ExpressiveShape.radius(ExpressiveShape.full),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: _toggle,
          child: widget.compact
              ? Tooltip(
                  message: meta.label,
                  child: SizedBox.square(
                    dimension: 32,
                    child: Center(
                      child: Icon(
                        meta.icon,
                        size: 16,
                        color: scheme.onSurfaceVariant,
                      ),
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
                      Icon(meta.icon, size: 15, color: scheme.onSurfaceVariant),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          meta.label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.labelMedium
                              ?.copyWith(
                                color: scheme.onSurfaceVariant,
                                fontWeight: FontWeight.w500,
                              ),
                        ),
                      ),
                      const SizedBox(width: 2),
                      Icon(
                        _portalCtrl.isShowing
                            ? Symbols.keyboard_arrow_up_rounded
                            : Symbols.keyboard_arrow_down_rounded,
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

  Widget _buildOverlay(
    BuildContext context,
    OverlayChildLayoutInfo layoutInfo,
  ) {
    final scheme = Theme.of(context).colorScheme;
    const items = [kPresetRequestReview, kPresetAuto, kPresetTurbo];

    return Stack(
      children: [
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            onTap: _close,
          ),
        ),
        AnchoredPopover(
          layoutInfo: layoutInfo,
          alignRight: true,
          child: PopoverMotion(
            alignment: Alignment.bottomRight,
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                minWidth: 332,
                maxWidth: 348,
                maxHeight: 420,
              ),
              child: Material(
                color: scheme.surfaceContainerHigh,
                elevation: 6,
                shadowColor: scheme.shadow,
                borderRadius: ExpressiveShape.radius(ExpressiveShape.large),
                clipBehavior: Clip.antiAlias,
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(6),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (final preset in items) _buildOption(context, preset),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildOption(BuildContext context, String preset) {
    final scheme = Theme.of(context).colorScheme;
    final meta = _metaFor(preset);
    final selected = widget.effectivePreset == preset;
    final isFromSettings = widget.globalPreset == preset;
    final secondary = selected
        ? scheme.onSecondaryContainer
        : scheme.onSurfaceVariant;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 1),
      child: Material(
        color: selected ? scheme.secondaryContainer : Colors.transparent,
        borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () {
            _close();
            widget.onSelected(preset);
          },
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Icon(meta.icon, size: 16, color: secondary),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            meta.label,
                            style: Theme.of(context).textTheme.titleSmall
                                ?.copyWith(
                                  fontWeight: FontWeight.w600,
                                  color: selected
                                      ? scheme.onSecondaryContainer
                                      : scheme.onSurface,
                                ),
                          ),
                          if (isFromSettings)
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Flexible(
                                  child: Text(
                                    context.tr('From settings'),
                                    style: Theme.of(context)
                                        .textTheme
                                        .labelSmall
                                        ?.copyWith(color: secondary),
                                  ),
                                ),
                                const SizedBox(width: 3),
                                Icon(
                                  Symbols.info_rounded,
                                  size: 12,
                                  color: secondary,
                                ),
                              ],
                            ),
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(
                        meta.description,
                        style: Theme.of(context).textTheme.bodySmall
                            ?.copyWith(color: secondary),
                      ),
                    ],
                  ),
                ),
                if (selected) ...[
                  const SizedBox(width: 8),
                  Icon(
                    Symbols.check_rounded,
                    size: 18,
                    color: scheme.onSecondaryContainer,
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  _PresetMeta _metaFor(String preset) => switch (preset) {
    kPresetRequestReview => _PresetMeta(
      label: context.tr('Request Review'),
      description: context.tr('Run commands in sandbox; ask before sensitive operations.'),
      icon: Symbols.lock_rounded,
    ),
    kPresetTurbo => _PresetMeta(
      label: 'Turbo',
      description: context.tr('Run all commands without restrictions.'),
      icon: Symbols.gpp_maybe_rounded,
    ),
    _ => _PresetMeta(
      label: context.tr('Auto'),
      description: context.tr('Automatically decide if commands run.'),
      icon: Symbols.shield_rounded,
    ),
  };
}

class _PresetMeta {
  const _PresetMeta({
    required this.label,
    required this.description,
    required this.icon,
  });

  final String label;
  final String description;
  final IconData icon;
}
