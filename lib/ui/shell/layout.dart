import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;

import '../design/design.dart';
import 'package:material_ui/material_ui.dart';

Duration motionDuration(BuildContext context) =>
    MediaQuery.disableAnimationsOf(context)
    ? Duration.zero
    : ExpressiveMotion.durationFast;

String openFolderLabel([TargetPlatform? platform]) =>
    switch (platform ?? defaultTargetPlatform) {
      TargetPlatform.windows => 'Open Folder in Explorer',
      TargetPlatform.macOS => 'Reveal in Finder',
      _ => 'Open Folder in File Manager',
    };

typedef WorkspaceWidths = ({double sidebar, double split, double inspector});

class WorkspaceWidthsTween extends Tween<WorkspaceWidths> {
  WorkspaceWidthsTween(WorkspaceWidths end) : super(end: end);

  @override
  WorkspaceWidths lerp(double t) => (
    sidebar: begin!.sidebar + (end!.sidebar - begin!.sidebar) * t,
    split: begin!.split + (end!.split - begin!.split) * t,
    inspector: begin!.inspector + (end!.inspector - begin!.inspector) * t,
  );
}

class WorkspacePanel extends StatefulWidget {
  const WorkspacePanel({
    super.key,
    required this.width,
    required this.targetWidth,
    required this.alignment,
    required this.child,
  });

  final double width;
  final double targetWidth;
  final Alignment alignment;
  final Widget? child;

  @override
  State<WorkspacePanel> createState() => _WorkspacePanelState();
}

class _WorkspacePanelState extends State<WorkspacePanel> {
  ({Widget child, double width})? _closing;

  @override
  void didUpdateWidget(WorkspacePanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.width == 0 || widget.child != null) {
      _closing = null;
    } else if (oldWidget.child case final child?) {
      _closing = (child: child, width: oldWidget.targetWidth);
    }
  }

  @override
  Widget build(BuildContext context) {
    final closing = widget.child == null;
    final child = widget.child ?? _closing?.child;
    final layoutWidth = _closing?.width ?? widget.targetWidth;
    final ratio = layoutWidth > 0
        ? (widget.width / layoutWidth).clamp(0.0, 1.0)
        : 1.0;
    // Gently fade only while closing in the final 35% of the slide; skip
    // Opacity (saveLayer) on open so heavy panels like Review slide in cleanly.
    final edgeOpacity = (!closing || MediaQuery.disableAnimationsOf(context))
        ? 1.0
        : (ratio / 0.35).clamp(0.0, 1.0);
    Widget? panelContent = child == null
        ? null
        : ClipRect(
            child: IgnorePointer(
              ignoring: closing,
              child: ExcludeSemantics(
                excluding: closing,
                child: ExcludeFocus(
                  excluding: closing,
                  child: OverflowBox(
                    alignment: widget.alignment,
                    minWidth: layoutWidth,
                    maxWidth: layoutWidth,
                    child: child,
                  ),
                ),
              ),
            ),
          );
    if (panelContent != null && edgeOpacity < 0.999) {
      panelContent = Opacity(opacity: edgeOpacity, child: panelContent);
    }
    return SizedBox(width: widget.width, child: panelContent);
  }
}
