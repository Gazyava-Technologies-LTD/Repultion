import 'dart:async';
import 'dart:math' as math;

import '../../../l10n/strings.dart';
import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/models.dart';
import '../../shell/navigation.dart';

/// Inserts [transcript] at the active cursor or at the end of a non-empty
/// selection of [ctrl] with smart spacing around neighboring text. Places the
/// caret at the end of the inserted transcript.
void insertTranscriptAtSelection(
  TextEditingController ctrl,
  String transcript,
) {
  final clean = transcript.trim();
  if (clean.isEmpty) return;

  final value = ctrl.value;
  final text = value.text;
  final selection = value.selection;
  final insertOffset = selection.isValid
      ? selection.end.clamp(0, text.length)
      : text.length;

  final before = text.substring(0, insertOffset);
  final after = text.substring(insertOffset);
  final startsWithPunctuation = RegExp(r'^[.,!?:;)\]}]|\s').hasMatch(clean);
  final endsBeforePunctuation = RegExp(r'^[.,!?:;)\]}]|\s').hasMatch(after);

  final needsLeadingSpace =
      before.isNotEmpty &&
      !RegExp(r'\s$').hasMatch(before) &&
      !startsWithPunctuation;
  final needsTrailingSpace = after.isNotEmpty && !endsBeforePunctuation;

  final prefix = needsLeadingSpace ? ' ' : '';
  final suffix = needsTrailingSpace ? ' ' : '';
  final nextText = '$before$prefix$clean$suffix$after';
  final nextOffset = before.length + prefix.length + clean.length;

  ctrl.value = TextEditingValue(
    text: nextText,
    selection: TextSelection.collapsed(offset: nextOffset),
  );
}

/// Focuses [inputFocusNode] only when no other control currently holds focus.
void focusComposerIfAppropriate(FocusNode inputFocusNode) {
  final primary = FocusManager.instance.primaryFocus;
  if (primary == null || primary is FocusScopeNode) {
    inputFocusNode.requestFocus();
  }
}

class ComposerVoiceButton extends StatelessWidget {
  const ComposerVoiceButton({
    super.key,
    required this.controller,
    this.targetKey = 'main',
    this.isSplit = false,
    this.enabled = true,
  });

  final AgyController controller;
  final String targetKey;
  final bool isSplit;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller.voiceChanges,
      builder: (context, _) {
        final state = controller.voiceState;
        final scheme = Theme.of(context).colorScheme;
        final reduceMotion = MediaQuery.disableAnimationsOf(context);
        final isOwnTarget =
            state.targetKey == null || state.targetKey == targetKey;
        final isRecordingHere = state.isRecording && isOwnTarget;
        final isTranscribingHere = state.isTranscribing && isOwnTarget;
        final isInstalling = state.isInstalling;
        final isCancelling = state.isCancelling;
        final activeElsewhere =
            state.isActive && !isOwnTarget && !isInstalling && !isCancelling;

        final VoidCallback? onPressed;
        final String tooltip;
        final Color backgroundColor;
        final Color foregroundColor;
        final Widget icon;

        if (isRecordingHere) {
          onPressed = () => controller.stopVoiceRecording();
          tooltip = context.tr('Stop recording and transcribe (Esc to cancel)');
          backgroundColor = scheme.errorContainer;
          foregroundColor = scheme.onErrorContainer;
          icon = const Icon(Icons.stop_rounded, size: 18);
        } else if (isTranscribingHere) {
          onPressed = () => controller.cancelVoiceInput();
          tooltip = context.tr('Transcribing… (click or Esc to cancel)');
          backgroundColor = scheme.secondaryContainer;
          foregroundColor = scheme.onSecondaryContainer;
          icon = SizedBox(
            width: 15,
            height: 15,
            child: reduceMotion
                ? Icon(
                    Icons.hourglass_top_rounded,
                    size: 15,
                    color: scheme.onSecondaryContainer,
                  )
                : CircularProgressIndicator(
                    strokeWidth: 2,
                    color: scheme.onSecondaryContainer,
                  ),
          );
        } else if (isInstalling) {
          onPressed = null;
          tooltip = context.tr('Downloading local voice model…');
          backgroundColor = scheme.surfaceContainerHigh;
          foregroundColor = scheme.onSurfaceVariant;
          icon = SizedBox(
            width: 15,
            height: 15,
            child: reduceMotion
                ? Icon(
                    Icons.downloading_rounded,
                    size: 15,
                    color: scheme.onSurfaceVariant,
                  )
                : CircularProgressIndicator(
                    strokeWidth: 2,
                    color: scheme.primary,
                  ),
          );
        } else if (isCancelling) {
          onPressed = null;
          tooltip = context.tr('Cancelling…');
          backgroundColor = scheme.surfaceContainerHigh;
          foregroundColor = scheme.onSurfaceVariant;
          icon = SizedBox(
            width: 15,
            height: 15,
            child: reduceMotion
                ? Icon(
                    Icons.hourglass_top_rounded,
                    size: 15,
                    color: scheme.onSurfaceVariant,
                  )
                : CircularProgressIndicator(
                    strokeWidth: 2,
                    color: scheme.onSurfaceVariant,
                  ),
          );
        } else if (activeElsewhere) {
          onPressed = null;
          tooltip = context.tr('Voice input is active in another pane');
          backgroundColor = Colors.transparent;
          foregroundColor = scheme.onSurface.withValues(alpha: 0.38);
          icon = const Icon(Icons.mic_off_outlined, size: 18);
        } else {
          onPressed = enabled
              ? () => controller.toggleVoiceInput(
                  targetKey: targetKey,
                  isSplit: isSplit,
                )
              : null;
          tooltip = enabled ? context.tr('Voice input') : context.tr('Start server to use voice input');
          backgroundColor = Colors.transparent;
          foregroundColor = enabled
              ? scheme.onSurfaceVariant
              : scheme.onSurface.withValues(alpha: 0.38);
          icon = const Icon(Icons.mic_none_rounded, size: 18);
        }

        return MergeSemantics(
          child: Tooltip(
            message: tooltip,
            child: FilledButton(
              onPressed: onPressed,
              style: FilledButton.styleFrom(
                backgroundColor: backgroundColor,
                foregroundColor: foregroundColor,
                disabledBackgroundColor: backgroundColor,
                disabledForegroundColor: foregroundColor.withValues(alpha: 0.5),
                elevation: 0,
                shadowColor: Colors.transparent,
                shape: ExpressiveShape.border(ExpressiveShape.small),
                side: isRecordingHere
                    ? BorderSide(color: scheme.error.withValues(alpha: 0.45))
                    : BorderSide.none,
                padding: EdgeInsets.zero,
                minimumSize: Size.zero,
                fixedSize: const Size.square(34),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                visualDensity: VisualDensity.standard,
              ),
              child: icon,
            ),
          ),
        );
      },
    );
  }
}

class ComposerVoiceStrip extends StatelessWidget {
  const ComposerVoiceStrip({
    super.key,
    required this.controller,
    this.targetKey = 'main',
    this.onOpenSettings,
    this.bottomPadding = 8,
  });

  final AgyController controller;
  final String targetKey;
  final VoidCallback? onOpenSettings;
  final double bottomPadding;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller.voiceChanges,
      builder: (context, _) {
        final state = controller.voiceState;
        final isOwnTarget =
            state.targetKey == null || state.targetKey == targetKey;
        final showPrompt =
            controller.voiceNeedsLocalSetupPrompt &&
            controller.voiceSetupPromptTargetKey == targetKey;
        final showRecording = state.isRecording && isOwnTarget;
        final showTranscribing = state.isTranscribing && isOwnTarget;
        final showInstalling =
            state.isInstalling &&
            (state.targetKey == targetKey ||
                (state.targetKey == null && targetKey == 'main'));
        final showCancelling =
            state.isCancelling &&
            (state.targetKey == targetKey ||
                (state.targetKey == null && targetKey == 'main'));
        final error = controller.voiceError;
        final showError =
            error != null &&
            error.isNotEmpty &&
            !state.isRecording &&
            !state.isTranscribing &&
            !state.isInstalling &&
            !state.isCancelling &&
            isOwnTarget;

        if (!showPrompt &&
            !showRecording &&
            !showTranscribing &&
            !showInstalling &&
            !showCancelling &&
            !showError) {
          return const SizedBox.shrink();
        }

        return Padding(
          padding: EdgeInsets.only(bottom: bottomPadding),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 6,
            children: [
              if (showRecording) _buildRecording(context, state),
              if (showTranscribing) _buildTranscribing(context, state),
              if (showInstalling) _buildInstalling(context, state),
              if (showCancelling) _buildCancelling(context, state),
              if (showPrompt) _buildSetupPrompt(context),
              if (showError) _buildError(context, error),
            ],
          ),
        );
      },
    );
  }

  Widget _buildShell(
    BuildContext context, {
    required Color backgroundColor,
    required Color borderColor,
    required Widget child,
  }) {
    return Material(
      color: backgroundColor,
      shape: RoundedRectangleBorder(
        borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
        side: BorderSide(color: borderColor),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        child: child,
      ),
    );
  }

  Widget _buildRecording(BuildContext context, VoiceState state) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    return _buildShell(
      context,
      backgroundColor: scheme.errorContainer.withValues(alpha: 0.35),
      borderColor: scheme.error.withValues(alpha: 0.4),
      child: Wrap(
        spacing: 10,
        runSpacing: 6,
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: scheme.error,
                ),
              ),
              const SizedBox(width: 8),
              _VoiceLevelBars(
                level: state.level,
                color: scheme.error,
                reduceMotion: reduceMotion,
              ),
              const SizedBox(width: 8),
              Text(
                state.formattedDuration,
                style: textTheme.labelMedium?.copyWith(
                  color: scheme.onSurface,
                  fontWeight: FontWeight.w600,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
          Wrap(
            spacing: 6,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              TextButton(
                onPressed: controller.cancelVoiceInput,
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                ),
                child: Text(context.tr('Cancel')),
              ),
              FilledButton.tonal(
                onPressed: () => controller.stopVoiceRecording(),
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                  backgroundColor: scheme.errorContainer,
                  foregroundColor: scheme.onErrorContainer,
                ),
                child: Text(context.tr('Done')),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildTranscribing(BuildContext context, VoiceState state) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    return _buildShell(
      context,
      backgroundColor: scheme.surfaceContainerHigh,
      borderColor: scheme.outlineVariant.withValues(alpha: 0.55),
      child: Wrap(
        spacing: 10,
        runSpacing: 6,
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 14,
                height: 14,
                child: reduceMotion
                    ? Icon(
                        Icons.graphic_eq_rounded,
                        size: 14,
                        color: scheme.primary,
                      )
                    : CircularProgressIndicator(
                        strokeWidth: 2,
                        color: scheme.primary,
                      ),
              ),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  context.tr(state.statusMessage ?? 'Transcribing audio…'),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: textTheme.bodySmall?.copyWith(color: scheme.onSurface),
                ),
              ),
            ],
          ),
          TextButton(
            onPressed: controller.cancelVoiceInput,
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            ),
            child: Text(context.tr('Cancel')),
          ),
        ],
      ),
    );
  }

  Widget _buildInstalling(BuildContext context, VoiceState state) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final progress = state.progress > 0 && state.progress <= 1.0
        ? state.progress
        : null;
    final pct = progress != null ? ' ${(progress * 100).round()}%' : '';
    return _buildShell(
      context,
      backgroundColor: scheme.surfaceContainerHigh,
      borderColor: scheme.primary.withValues(alpha: 0.35),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 4,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.downloading_rounded,
                    size: 15,
                    color: scheme.primary,
                  ),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      '${context.tr(state.statusMessage ?? 'Downloading local voice engine…')}$pct',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.bodySmall?.copyWith(
                        color: scheme.onSurface,
                      ),
                    ),
                  ),
                ],
              ),
              TextButton(
                onPressed: controller.cancelVoiceInput,
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                ),
                child: Text(context.tr('Cancel')),
              ),
            ],
          ),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: progress ?? (reduceMotion ? 0.35 : null),
              minHeight: 4,
              backgroundColor: scheme.surfaceContainerHighest,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCancelling(BuildContext context, VoiceState state) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    return _buildShell(
      context,
      backgroundColor: scheme.surfaceContainerHigh,
      borderColor: scheme.outlineVariant.withValues(alpha: 0.55),
      child: Row(
        children: [
          SizedBox(
            width: 14,
            height: 14,
            child: reduceMotion
                ? Icon(
                    Icons.hourglass_top_rounded,
                    size: 14,
                    color: scheme.onSurfaceVariant,
                  )
                : CircularProgressIndicator(
                    strokeWidth: 2,
                    color: scheme.onSurfaceVariant,
                  ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              context.tr(state.statusMessage ?? 'Cancelling…'),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: textTheme.bodySmall?.copyWith(color: scheme.onSurface),
            ),
          ),
        ],
      ),
    );
  }

  VoidCallback? _resolveOpenSettings(BuildContext context) {
    if (onOpenSettings != null) return onOpenSettings;
    VoidCallback? resolved;
    context.visitAncestorElements((element) {
      if (element is StatefulElement) {
        if (element.state case final ShellNavigation nav) {
          resolved = () {
            if (element.mounted) unawaited(nav.openSettings());
          };
          return false;
        }
      }
      return true;
    });
    return resolved;
  }

  Widget _buildSetupPrompt(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final openSettings = _resolveOpenSettings(context);
    return _buildShell(
      context,
      backgroundColor: scheme.surfaceContainerHigh,
      borderColor: scheme.outlineVariant.withValues(alpha: 0.65),
      child: Wrap(
        spacing: 8,
        runSpacing: 6,
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.mic_none_rounded, size: 16, color: scheme.primary),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  context.tr('Install the local speech engine to dictate offline.'),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: textTheme.bodySmall?.copyWith(color: scheme.onSurface),
                ),
              ),
            ],
          ),
          Wrap(
            spacing: 4,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              FilledButton.tonal(
                onPressed: () => controller.installLocalVoiceEngine(),
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                ),
                child: Text(context.tr('Install')),
              ),
              if (openSettings != null)
                TextButton(
                  onPressed: () {
                    controller.dismissVoicePrompt();
                    openSettings();
                  },
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                  ),
                  child: Text(context.tr('Settings')),
                ),
              IconButton(
                tooltip: context.tr('Dismiss'),
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.all(4),
                constraints: const BoxConstraints(),
                onPressed: controller.dismissVoicePrompt,
                icon: Icon(
                  Icons.close_rounded,
                  size: 14,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildError(BuildContext context, String error) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return _buildShell(
      context,
      backgroundColor: scheme.errorContainer.withValues(alpha: 0.45),
      borderColor: scheme.error.withValues(alpha: 0.45),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Icon(Icons.error_outline_rounded, size: 16, color: scheme.error),
          const SizedBox(width: 8),
          Expanded(
            child: Tooltip(
              message: error,
              child: Text(
                error,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: textTheme.bodySmall?.copyWith(color: scheme.onSurface),
              ),
            ),
          ),
          const SizedBox(width: 4),
          IconButton(
            tooltip: context.tr('Dismiss error'),
            visualDensity: VisualDensity.compact,
            padding: const EdgeInsets.all(4),
            constraints: const BoxConstraints(),
            onPressed: controller.dismissVoiceError,
            icon: Icon(
              Icons.close_rounded,
              size: 14,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}

class _VoiceLevelBars extends StatelessWidget {
  const _VoiceLevelBars({
    required this.level,
    required this.color,
    required this.reduceMotion,
  });

  final double level;
  final Color color;
  final bool reduceMotion;

  static const _weights = [0.45, 0.72, 0.92, 1.0, 0.88, 0.65, 0.4];

  @override
  Widget build(BuildContext context) {
    final clamped = level.clamp(0.0, 1.0);
    return SizedBox(
      height: 16,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.center,
        spacing: 2,
        children: [
          for (var i = 0; i < _weights.length; i++)
            Container(
              width: 3,
              height: 16,
              alignment: Alignment.center,
              child: Transform.scale(
                scaleY: reduceMotion
                    ? 0.25 + 0.55 * _weights[i]
                    : math.max(
                        0.18,
                        math.min(1.0, 0.18 + clamped * _weights[i] * 0.95),
                      ),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: color.withValues(alpha: 0.85),
                    borderRadius: BorderRadius.circular(2),
                  ),
                  child: const SizedBox(width: 3, height: 16),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
