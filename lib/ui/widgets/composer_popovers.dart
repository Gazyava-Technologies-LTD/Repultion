import 'package:material_ui/material_ui.dart';

import '../../l10n/strings.dart';
import '../design/design.dart';
import '../../core/models.dart';
import 'agy_search_field.dart';
import 'popover_motion.dart';

/// Antigravity 2.0 `+` Add Context popover (`Files`, `Folder`, `Mentions`,
/// `Actions`, `Browser`, `Drive`).
class AddContextButton extends StatefulWidget {
  const AddContextButton({
    super.key,
    required this.enabled,
    required this.onPickFiles,
    this.onPickFolder,
    required this.onInsertMention,
    required this.onInsertAction,
    this.onInsertBrowser,
    this.onSetupDrive,
  });

  final bool enabled;
  final VoidCallback onPickFiles;
  final VoidCallback? onPickFolder;
  final VoidCallback onInsertMention;
  final VoidCallback onInsertAction;
  final VoidCallback? onInsertBrowser;
  final VoidCallback? onSetupDrive;

  @override
  State<AddContextButton> createState() => _AddContextButtonState();
}

class _AddContextButtonState extends State<AddContextButton> {
  final OverlayPortalController _portalCtrl = OverlayPortalController();

  void _toggle() {
    if (!widget.enabled) return;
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
    return OverlayPortal.overlayChildLayoutBuilder(
      controller: _portalCtrl,
      overlayChildBuilder: (context, layoutInfo) => PopoverFocus(
        onDismiss: _close,
        child: _buildOverlay(context, layoutInfo),
      ),
      child: Semantics(
        button: true,
        enabled: widget.enabled,
        child: Tooltip(
          message: context.tr('Add context'),
          child: Material(
            color: _portalCtrl.isShowing
                ? scheme.surfaceContainerHigh
                : Colors.transparent,
            borderRadius: ExpressiveShape.radius(ExpressiveShape.full),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: widget.enabled ? _toggle : null,
              child: SizedBox.square(
                dimension: 32,
                child: Center(
                  child: Icon(
                    Symbols.add_rounded,
                    size: 18,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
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
          child: PopoverMotion(
            alignment: Alignment.bottomLeft,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 204, maxWidth: 224),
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
                      Padding(
                        padding: const EdgeInsets.fromLTRB(10, 6, 10, 4),
                        child: Text(
                          context.tr('Add Context'),
                          style: Theme.of(context).textTheme.titleSmall,
                        ),
                      ),
                      _row(
                        context,
                        icon: Symbols.attach_file_rounded,
                        label: context.tr('Files'),
                        onTap: () {
                          _close();
                          widget.onPickFiles();
                        },
                      ),
                      if (widget.onPickFolder != null)
                        _row(
                          context,
                          icon: Symbols.folder_rounded,
                          label: context.tr('Folder'),
                          onTap: () {
                            _close();
                            widget.onPickFolder!();
                          },
                        ),
                      _row(
                        context,
                        icon: Symbols.alternate_email_rounded,
                        label: context.tr('Mentions'),
                        onTap: () {
                          _close();
                          widget.onInsertMention();
                        },
                      ),
                      _row(
                        context,
                        icon: Symbols.edit_note_rounded,
                        label: context.tr('Actions'),
                        onTap: () {
                          _close();
                          widget.onInsertAction();
                        },
                      ),
                      if (widget.onInsertBrowser != null)
                        _row(
                          context,
                          icon: Symbols.language_rounded,
                          label: context.tr('Browser'),
                          onTap: () {
                            _close();
                            widget.onInsertBrowser!();
                          },
                        ),
                      if (widget.onSetupDrive != null)
                        _row(
                          context,
                          icon: Symbols.add_to_drive_rounded,
                          label: 'Drive',
                          trailing: Text(
                            context.tr('Set up'),
                            textAlign: TextAlign.end,
                            style: Theme.of(context).textTheme.labelSmall
                                ?.copyWith(
                                  color: scheme.primary,
                                  fontWeight: FontWeight.w600,
                                ),
                          ),
                          onTap: () {
                            _close();
                            widget.onSetupDrive!();
                          },
                        ),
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

  Widget _row(
    BuildContext context, {
    required IconData icon,
    required String label,
    Widget? trailing,
    required VoidCallback onTap,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: Colors.transparent,
      borderRadius: BorderRadius.circular(8),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          child: LayoutBuilder(
            builder: (context, constraints) => Row(
              children: [
                Icon(icon, size: 16, color: scheme.onSurfaceVariant),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    label,
                    style: Theme.of(context).textTheme.bodySmall
                        ?.copyWith(color: scheme.onSurface),
                  ),
                ),
                if (trailing != null) ...[
                  const SizedBox(width: 8),
                  ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: constraints.maxWidth / 3,
                    ),
                    child: trailing,
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Antigravity 2.0 `This Computer ⌄` / `Cloud ⌄` environment selector popover.
class EnvironmentPickerButton extends StatefulWidget {
  const EnvironmentPickerButton({
    super.key,
    required this.isCloud,
    required this.onSelected,
    this.cloudAvailable = false,
    this.cloudUnavailableReason,
    this.activeSshRemote,
    this.connectedSshRemotes = const {},
    this.availableSshRemotes = const [],
    this.connectingSsh = false,
    this.onSelectSshRemote,
    this.onQuickConnectSsh,
    this.onConnectSshHost,
    this.onDisconnectSshRemote,
  });

  final bool isCloud;
  final ValueChanged<String> onSelected;
  final bool cloudAvailable;
  final String? cloudUnavailableReason;
  final RemoteHostDescriptor? activeSshRemote;
  final Map<String, RemoteHostDescriptor> connectedSshRemotes;
  final List<RemoteHostDescriptor> availableSshRemotes;
  final bool connectingSsh;
  final ValueChanged<String?>? onSelectSshRemote;
  final ValueChanged<RemoteHostDescriptor>? onQuickConnectSsh;
  final VoidCallback? onConnectSshHost;
  final ValueChanged<String>? onDisconnectSshRemote;

  @override
  State<EnvironmentPickerButton> createState() => _EnvironmentPickerButtonState();
}

class _EnvironmentPickerButtonState extends State<EnvironmentPickerButton> {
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
    final activeSsh = widget.activeSshRemote;
    final isSsh = activeSsh != null;
    final isCloud = !isSsh && widget.isCloud;

    final label = isSsh
        ? activeSsh.displayName
        : (isCloud ? context.tr('Remote') : context.tr('This Computer'));
    final icon = isSsh
        ? Symbols.terminal_rounded
        : (isCloud ? Symbols.cloud_rounded : Symbols.desktop_windows_rounded);

    return OverlayPortal.overlayChildLayoutBuilder(
      controller: _portalCtrl,
      overlayChildBuilder: (context, layoutInfo) => PopoverFocus(
        onDismiss: _close,
        child: _buildOverlay(context, layoutInfo),
      ),
      child: Material(
        color: _portalCtrl.isShowing || isCloud || isSsh
            ? scheme.surfaceContainerHigh
            : Colors.transparent,
        borderRadius: BorderRadius.circular(8),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: _toggle,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (widget.connectingSsh)
                  SizedBox(
                    width: 15,
                    height: 15,
                    child: CircularProgressIndicator(
                      strokeWidth: 1.8,
                      padding: EdgeInsets.zero,
                      color: scheme.primary,
                    ),
                  )
                else
                  Icon(
                    icon,
                    size: 14,
                    color: (isCloud || isSsh)
                        ? scheme.primary
                        : scheme.onSurfaceVariant,
                  ),
                if (isSsh) ...[
                  const SizedBox(width: 4),
                  Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      color: AgyStatusColors.positive(context),
                      shape: BoxShape.circle,
                    ),
                  ),
                ],
                const SizedBox(width: 5),
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      fontWeight: FontWeight.w500,
                      color: (isCloud || isSsh)
                          ? scheme.onSurface
                          : scheme.onSurfaceVariant,
                    ),
                  ),
                ),
                const SizedBox(width: 2),
                Icon(
                  Symbols.keyboard_arrow_down_rounded,
                  size: 14,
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
    final textTheme = Theme.of(context).textTheme;
    final activeSsh = widget.activeSshRemote;
    final isSsh = activeSsh != null;
    final connected = widget.connectedSshRemotes;
    final connectedHops = connected.values.map((v) => v.remoteMultiHop).toSet();
    final quickHosts = widget.availableSshRemotes
        .where((r) => !connectedHops.contains(r.remoteMultiHop))
        .take(4)
        .toList();
    final showSshSection =
        widget.onConnectSshHost != null ||
        connected.isNotEmpty ||
        quickHosts.isNotEmpty;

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
          child: PopoverMotion(
            alignment: Alignment.bottomLeft,
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                minWidth: 256,
                maxWidth: 288,
                maxHeight: 380,
              ),
              child: Material(
                color: scheme.surfaceContainerHigh,
                elevation: 6,
                shadowColor: scheme.shadow,
                borderRadius: BorderRadius.circular(12),
                clipBehavior: Clip.antiAlias,
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(6),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _envOption(
                        context,
                        icon: Symbols.desktop_windows_rounded,
                        title: context.tr('This Computer'),
                        subtitle: context.tr('Run locally with your files and tools.'),
                        selected: !isSsh && !widget.isCloud,
                        onTap: () {
                          _close();
                          if (isSsh) {
                            widget.onSelectSshRemote?.call(null);
                          }
                          widget.onSelected('local');
                        },
                      ),
                      Builder(
                        builder: (context) {
                          final reason = widget.cloudUnavailableReason?.trim();
                          final cloudEnabled =
                              widget.cloudAvailable &&
                              (reason == null || reason.isEmpty);
                          return _envOption(
                            context,
                            icon: Symbols.cloud_rounded,
                            title: context.tr('Remote'),
                            subtitle: cloudEnabled
                                ? context.tr('Run in a remote sandbox environment.')
                                : (reason != null && reason.isNotEmpty
                                      ? reason
                                      : context.tr('Remote sandbox environment is unavailable.')),
                            selected: !isSsh && widget.isCloud,
                            enabled: cloudEnabled,
                            onTap: () {
                              _close();
                              if (isSsh) {
                                widget.onSelectSshRemote?.call(null);
                              }
                              widget.onSelected('cloud');
                            },
                          );
                        },
                      ),
                      if (showSshSection) ...[
                        Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 4,
                            vertical: 4,
                          ),
                          child: Divider(
                            height: 1,
                            color: scheme.outlineVariant.withValues(
                              alpha: 0.45,
                            ),
                          ),
                        ),
                        if (connected.isNotEmpty || quickHosts.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.fromLTRB(8, 2, 8, 4),
                            child: Text(
                              context.tr('SSH Hosts'),
                              style: textTheme.labelSmall?.copyWith(
                                color: scheme.onSurfaceVariant,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        for (final entry in connected.entries)
                          _sshHostRow(
                            context,
                            title: entry.value.displayName,
                            subtitle: entry.value.hostTarget,
                            connected: true,
                            selected:
                                activeSsh?.remoteMultiHop ==
                                entry.value.remoteMultiHop,
                            onTap: () {
                              _close();
                              widget.onSelectSshRemote?.call(entry.key);
                            },
                            onDisconnect: widget.onDisconnectSshRemote == null
                                ? null
                                : () {
                                    _close();
                                    widget.onDisconnectSshRemote!(entry.key);
                                  },
                          ),
                        for (final desc in quickHosts)
                          _sshHostRow(
                            context,
                            title: desc.displayName,
                            subtitle: desc.hostTarget,
                            connected: false,
                            selected: false,
                            onTap: () {
                              _close();
                              widget.onQuickConnectSsh?.call(desc);
                            },
                          ),
                        if (widget.onConnectSshHost != null)
                          Material(
                            color: Colors.transparent,
                            borderRadius: BorderRadius.circular(8),
                            clipBehavior: Clip.antiAlias,
                            child: InkWell(
                              onTap: () {
                                _close();
                                widget.onConnectSshHost!();
                              },
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 7,
                                ),
                                child: Row(
                                  children: [
                                    Icon(
                                      Symbols.add_rounded,
                                      size: 16,
                                      color: scheme.onSurfaceVariant,
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        context.tr('Connect to SSH Host…'),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: textTheme.labelMedium?.copyWith(
                                          color: scheme.onSurface,
                                          fontWeight: FontWeight.w500,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                      ],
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

  Widget _sshHostRow(
    BuildContext context, {
    required String title,
    required String subtitle,
    required bool connected,
    required bool selected,
    required VoidCallback onTap,
    VoidCallback? onDisconnect,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return Material(
      color: selected ? scheme.secondaryContainer : Colors.transparent,
      borderRadius: BorderRadius.circular(8),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          child: Row(
            children: [
              Icon(
                Symbols.terminal_rounded,
                size: 15,
                color: selected
                    ? scheme.onSecondaryContainer
                    : scheme.onSurfaceVariant,
              ),
              const SizedBox(width: 8),
              if (connected) ...[
                Container(
                  width: 6,
                  height: 6,
                  decoration: BoxDecoration(
                    color: AgyStatusColors.positive(context),
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 6),
              ],
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.labelMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                        color: selected
                            ? scheme.onSecondaryContainer
                            : scheme.onSurface,
                      ),
                    ),
                    if (subtitle != title && subtitle.isNotEmpty)
                      Text(
                        subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.labelSmall?.copyWith(
                          color: selected
                              ? scheme.onSecondaryContainer
                              : scheme.onSurfaceVariant,
                        ),
                      ),
                  ],
                ),
              ),
              if (onDisconnect != null)
                Tooltip(
                  message: context.tr('Disconnect'),
                  child: InkResponse(
                    radius: 14,
                    onTap: onDisconnect,
                    child: Padding(
                      padding: const EdgeInsets.all(2),
                      child: Icon(
                        Symbols.link_off_rounded,
                        size: 14,
                        color: selected
                            ? scheme.onSecondaryContainer
                            : scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                )
              else if (selected)
                Icon(
                  Symbols.check_rounded,
                  size: 15,
                  color: scheme.onSecondaryContainer,
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _envOption(
    BuildContext context, {
    required IconData icon,
    required String title,
    required String subtitle,
    required bool selected,
    bool enabled = true,
    required VoidCallback onTap,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final disabledColor = scheme.onSurface.withValues(alpha: 0.38);
    final iconColor = !enabled
        ? disabledColor
        : (selected ? scheme.onSecondaryContainer : scheme.onSurfaceVariant);
    final titleColor = !enabled
        ? disabledColor
        : (selected ? scheme.onSecondaryContainer : scheme.onSurface);
    final subtitleColor = !enabled
        ? disabledColor
        : (selected ? scheme.onSecondaryContainer : scheme.onSurfaceVariant);
    final tile = Material(
      color: selected && enabled ? scheme.secondaryContainer : Colors.transparent,
      borderRadius: BorderRadius.circular(8),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: enabled ? onTap : null,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          child: Row(
            children: [
              Icon(icon, size: 16, color: iconColor),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: Theme.of(context).textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                        color: titleColor,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: subtitleColor,
                      ),
                    ),
                  ],
                ),
              ),
              if (selected && enabled) ...[
                const SizedBox(width: 8),
                Icon(
                  Symbols.check_rounded,
                  size: 16,
                  color: scheme.onSecondaryContainer,
                ),
              ],
            ],
          ),
        ),
      ),
    );
    if (!enabled) {
      return Tooltip(message: subtitle, child: tile);
    }
    return tile;
  }
}

/// Antigravity 2.0 searchable `Project` selector popover (`Search Projects`,
/// compact scrollable list, `New Project`, `No Project`).
class ProjectPickerButton extends StatefulWidget {
  const ProjectPickerButton({
    super.key,
    required this.projects,
    required this.selected,
    required this.onSelected,
    required this.onCreateNewProject,
  });

  final List<ProjectItem> projects;
  final ProjectItem? selected;
  final ValueChanged<ProjectItem?> onSelected;
  final VoidCallback onCreateNewProject;

  @override
  State<ProjectPickerButton> createState() => _ProjectPickerButtonState();
}

class _ProjectPickerButtonState extends State<ProjectPickerButton> {
  final OverlayPortalController _portalCtrl = OverlayPortalController();
  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  String _query = '';

  @override
  void dispose() {
    _searchCtrl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  void _toggle() {
    if (_portalCtrl.isShowing) {
      _close();
    } else {
      setState(() {
        _searchCtrl.clear();
        _query = '';
      });
      _portalCtrl.show();
    }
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
    final sel = widget.selected;

    return OverlayPortal.overlayChildLayoutBuilder(
      controller: _portalCtrl,
      overlayChildBuilder: (context, layoutInfo) => PopoverFocus(
        onDismiss: _close,
        child: _buildOverlay(context, layoutInfo),
      ),
      child: Material(
        color: sel != null || _portalCtrl.isShowing
            ? scheme.surfaceContainerHigh
            : Colors.transparent,
        borderRadius: BorderRadius.circular(8),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: _toggle,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  sel != null
                      ? (sel.isCloud
                            ? Symbols.cloud_rounded
                            : Symbols.folder_rounded)
                      : Symbols.folder_off_rounded,
                  size: 14,
                  color: sel != null ? scheme.onSurface : scheme.onSurfaceVariant,
                ),
                const SizedBox(width: 5),
                Flexible(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 160),
                    child: Text(
                      sel != null ? sel.name : context.tr('No Project'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.labelSmall?.copyWith(
                            fontWeight: sel != null ? FontWeight.w600 : FontWeight.w500,
                            color: sel != null
                                ? scheme.onSurface
                                : scheme.onSurfaceVariant,
                          ),
                    ),
                  ),
                ),
                const SizedBox(width: 2),
                Icon(
                  Symbols.keyboard_arrow_down_rounded,
                  size: 14,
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
    final filtered = widget.projects
        .where(
          (p) =>
              _query.isEmpty ||
              p.name.toLowerCase().contains(_query.toLowerCase()),
        )
        .toList();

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
          child: PopoverMotion(
            alignment: Alignment.bottomLeft,
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                minWidth: 256,
                maxWidth: 276,
                maxHeight: 360,
              ),
              child: Material(
                color: scheme.surfaceContainerHigh,
                elevation: 6,
                shadowColor: scheme.shadow,
                borderRadius: BorderRadius.circular(12),
                clipBehavior: Clip.antiAlias,
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final search = Padding(
                      padding: const EdgeInsets.fromLTRB(8, 8, 8, 4),
                      child: AgySearchField(
                        controller: _searchCtrl,
                        hintText: context.tr('Search Projects'),
                        focusNode: _searchFocus,
                        autofocus: true,
                        onChanged: (v) => setState(() => _query = v.trim()),
                      ),
                    );
                    final results = Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          for (final proj in filtered)
                            _projectRow(
                              context,
                              icon: proj.isCloud
                                  ? Symbols.cloud_rounded
                                  : Symbols.folder_rounded,
                              label: proj.name,
                              selected: widget.selected?.id == proj.id,
                              onTap: () {
                                _close();
                                widget.onSelected(proj);
                              },
                            ),
                          if (filtered.isEmpty)
                            Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 10,
                              ),
                              child: Text(
                                context.tr('No matching projects'),
                                style: Theme.of(context).textTheme.labelSmall
                                    ?.copyWith(color: scheme.onSurfaceVariant),
                              ),
                            ),
                        ],
                      ),
                    );
                    final actions = Padding(
                      padding: const EdgeInsets.fromLTRB(6, 4, 6, 6),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          _projectRow(
                            context,
                            icon: Symbols.create_new_folder_rounded,
                            label: context.tr('New Project'),
                            selected: false,
                            onTap: () {
                              _close();
                              widget.onCreateNewProject();
                            },
                          ),
                          _projectRow(
                            context,
                            icon: Symbols.folder_off_rounded,
                            label: context.tr('No Project'),
                            selected: widget.selected == null,
                            onTap: () {
                              _close();
                              widget.onSelected(null);
                            },
                          ),
                        ],
                      ),
                    );
                    final textScaler = MediaQuery.textScalerOf(context);
                    if (constraints.maxHeight < 40 + textScaler.scale(20)) {
                      return SingleChildScrollView(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [search, results, actions],
                        ),
                      );
                    }
                    final scrollTogether =
                        constraints.maxHeight < 114 + textScaler.scale(52);
                    return Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        search,
                        Flexible(
                          child: SingleChildScrollView(
                            child: scrollTogether
                                ? Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.stretch,
                                    children: [results, actions],
                                  )
                                : results,
                          ),
                        ),
                        if (!scrollTogether) actions,
                      ],
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _projectRow(
    BuildContext context, {
    required IconData icon,
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: selected ? scheme.secondaryContainer : Colors.transparent,
      borderRadius: BorderRadius.circular(8),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          child: Row(
            children: [
              Icon(
                icon,
                size: 15,
                color: selected
                    ? scheme.onSecondaryContainer
                    : scheme.onSurfaceVariant,
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                    color: selected
                        ? scheme.onSecondaryContainer
                        : scheme.onSurface,
                  ),
                ),
              ),
              if (selected) ...[
                const SizedBox(width: 8),
                Icon(
                  Symbols.check_rounded,
                  size: 16,
                  color: scheme.onSecondaryContainer,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
