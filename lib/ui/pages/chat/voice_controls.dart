import 'dart:math' as math;

import '../../../l10n/strings.dart';
import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/models.dart';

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
        final isCancelling = state.isCancelling;
        final activeElsewhere = state.isActive && !isOwnTarget && !isCancelling;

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
          icon = const Icon(Symbols.stop_rounded, size: 18);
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
                    Symbols.hourglass_top_rounded,
                    size: 15,
                    color: scheme.onSecondaryContainer,
                  )
                : CircularProgressIndicator(
                    strokeWidth: 2,
                    padding: EdgeInsets.zero,
                    color: scheme.onSecondaryContainer,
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
                    Symbols.hourglass_top_rounded,
                    size: 15,
                    color: scheme.onSurfaceVariant,
                  )
                : CircularProgressIndicator(
                    strokeWidth: 2,
                    padding: EdgeInsets.zero,
                    color: scheme.onSurfaceVariant,
                  ),
          );
        } else if (activeElsewhere) {
          onPressed = null;
          tooltip = context.tr('Voice input is active in another pane');
          backgroundColor = Colors.transparent;
          foregroundColor = scheme.onSurface.withValues(alpha: 0.38);
          icon = const Icon(Symbols.mic_off_rounded, size: 18);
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
          icon = const Icon(Symbols.mic_none_rounded, size: 18);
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
        final showRecording = state.isRecording && isOwnTarget;
        final showTranscribing = state.isTranscribing && isOwnTarget;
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
            !state.isCancelling &&
            isOwnTarget;

        if (!showRecording &&
            !showTranscribing &&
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
              if (showCancelling) _buildCancelling(context, state),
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
    final interim = controller.voiceInterimTranscript;
    return _buildShell(
      context,
      backgroundColor: scheme.errorContainer.withValues(alpha: 0.35),
      borderColor: scheme.error.withValues(alpha: 0.4),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6,
        children: [
          Wrap(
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
          if (interim.isNotEmpty)
            Text(
              interim,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
                fontStyle: FontStyle.italic,
              ),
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
                        Symbols.graphic_eq_rounded,
                        size: 14,
                        color: scheme.primary,
                      )
                    : CircularProgressIndicator(
                        strokeWidth: 2,
                        padding: EdgeInsets.zero,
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
                    Symbols.hourglass_top_rounded,
                    size: 14,
                    color: scheme.onSurfaceVariant,
                  )
                : CircularProgressIndicator(
                    strokeWidth: 2,
                    padding: EdgeInsets.zero,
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
          Icon(Symbols.error_rounded, size: 16, color: scheme.error),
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
              Symbols.close_rounded,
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

/// Official Antigravity 2.0 Voice Mode icon: 3 vertical rounded soundwave bars
/// paired with a 4-point Gemini sparkle star in the top-right corner.
class VoiceModeIcon extends StatelessWidget {
  const VoiceModeIcon({
    super.key,
    required this.color,
    this.size = 18,
  });

  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      size: Size.square(size),
      painter: _VoiceModeIconPainter(color: color),
    );
  }
}

class _VoiceModeIconPainter extends CustomPainter {
  const _VoiceModeIconPainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final s = size.shortestSide;
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.fill
      ..isAntiAlias = true;

    final barWidth = s * 0.115;
    final barRadius = Radius.circular(barWidth / 2);

    void drawBar(double cx, double top, double bottom) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTRB(cx - barWidth / 2, top, cx + barWidth / 2, bottom),
          barRadius,
        ),
        paint,
      );
    }

    // Three balanced vertical audio bars shifted slightly left-down,
    // leaving room for the 4-point sparkle at the top-right.
    drawBar(s * 0.24, s * 0.44, s * 0.80);
    drawBar(s * 0.43, s * 0.30, s * 0.88);
    drawBar(s * 0.62, s * 0.47, s * 0.77);

    // 4-point Gemini sparkle star at top-right.
    final starCx = s * 0.76;
    final starCy = s * 0.24;
    final outer = s * 0.20;
    final inner = s * 0.055;
    final star = Path()
      ..moveTo(starCx, starCy - outer)
      ..quadraticBezierTo(starCx + inner, starCy - inner, starCx + outer, starCy)
      ..quadraticBezierTo(starCx + inner, starCy + inner, starCx, starCy + outer)
      ..quadraticBezierTo(starCx - inner, starCy + inner, starCx - outer, starCy)
      ..quadraticBezierTo(starCx - inner, starCy - inner, starCx, starCy - outer)
      ..close();
    canvas.drawPath(star, paint);
  }

  @override
  bool shouldRepaint(covariant _VoiceModeIconPainter oldDelegate) =>
      oldDelegate.color != color;
}

class ComposerVoiceModeBar extends StatelessWidget {
  const ComposerVoiceModeBar({
    super.key,
    required this.controller,
    this.bottomPadding = 8,
  });

  final AgyController controller;
  final double bottomPadding;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller.voiceChanges,
      builder: (context, _) {
        final state = controller.voiceModeState;
        final error = controller.voiceModeError;
        final showActive = state.isActive;
        final showError = !showActive && error != null && error.isNotEmpty;

        if (!showActive && !showError) {
          return const SizedBox.shrink();
        }

        return Padding(
          padding: EdgeInsets.only(bottom: bottomPadding),
          child: showActive
              ? _buildActive(context, state)
              : _buildError(context, error!),
        );
      },
    );
  }

  Widget _buildActive(BuildContext context, VoiceModeState state) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final isSpeaking = state.isSpeaking;
    final isConnecting = state.isConnecting || state.isRetrying;
    final isStopping = state.isStopping;
    final accentColor = state.muted
        ? scheme.onSurfaceVariant
        : isSpeaking
        ? scheme.tertiary
        : scheme.primary;
    final activeLevel = state.muted
        ? 0.0
        : isSpeaking
        ? state.agentLevel
        : state.micLevel;

    final statusLabel = switch (state.phase) {
      VoiceModePhase.connecting =>
        context.tr(state.statusMessage ?? 'Connecting…'),
      VoiceModePhase.retrying =>
        context.tr(state.statusMessage ?? 'Reconnecting…'),
      VoiceModePhase.stopping => context.tr(state.statusMessage ?? 'Ending…'),
      VoiceModePhase.speaking => context.tr('Speaking'),
      VoiceModePhase.listening =>
        state.muted ? context.tr('Muted') : context.tr('Listening'),
      VoiceModePhase.idle => '',
    };

    final userText = state.userTranscript?.trim() ?? '';
    final agentText = state.agentTranscript?.trim() ?? '';
    final activeCaption = isSpeaking
        ? (agentText.isNotEmpty ? agentText : userText)
        : (userText.isNotEmpty ? userText : agentText);
    final captionIsAgent = isSpeaking
        ? agentText.isNotEmpty
        : (userText.isEmpty && agentText.isNotEmpty);

    return Material(
      key: const ValueKey('voice_mode_bar'),
      color: scheme.surfaceContainerHigh,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(
          color: scheme.outlineVariant.withValues(alpha: 0.45),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(10, 7, 8, 7),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(
              spacing: 8,
              runSpacing: 6,
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 28,
                      height: 28,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: accentColor.withValues(alpha: 0.14),
                      ),
                      alignment: Alignment.center,
                      child: (isConnecting || isStopping)
                          ? SizedBox(
                              width: 14,
                              height: 14,
                              child: reduceMotion
                                  ? Icon(
                                      Symbols.graphic_eq_rounded,
                                      size: 14,
                                      color: accentColor,
                                    )
                                  : CircularProgressIndicator(
                                      strokeWidth: 2,
                                      padding: EdgeInsets.zero,
                                      color: accentColor,
                                    ),
                            )
                          : _VoiceModeOrbBars(
                              level: activeLevel,
                              color: accentColor,
                              muted: state.muted,
                              reduceMotion: reduceMotion,
                            ),
                    ),
                    const SizedBox(width: 9),
                    Flexible(
                      child: Text(
                        statusLabel,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.labelLarge?.copyWith(
                          color: scheme.onSurface,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      '·',
                      style: textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant.withValues(alpha: 0.6),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      state.formattedDuration,
                      style: textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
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
                    Tooltip(
                      message: context.tr('Playback speed ({0})', [state.formattedSpeed]),
                      child: Material(
                        color: scheme.surfaceContainerHighest.withValues(
                          alpha: 0.7,
                        ),
                        shape: const StadiumBorder(),
                        clipBehavior: Clip.antiAlias,
                        child: InkWell(
                          key: const ValueKey('btn_voice_mode_speed'),
                          onTap: isStopping
                              ? null
                              : controller.cycleVoiceModeSpeed,
                          child: Container(
                            constraints: const BoxConstraints(
                              minWidth: 42,
                              minHeight: 30,
                            ),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                            ),
                            alignment: Alignment.center,
                            child: Text(
                              state.formattedSpeed,
                              style: textTheme.labelSmall?.copyWith(
                                color: scheme.onSurfaceVariant,
                                fontWeight: FontWeight.w600,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                    Tooltip(
                      message: state.muted
                          ? context.tr('Unmute microphone')
                          : context.tr('Mute microphone'),
                      child: IconButton(
                        key: const ValueKey('btn_voice_mode_mute'),
                        onPressed: isStopping
                            ? null
                            : controller.toggleVoiceModeMute,
                        style: IconButton.styleFrom(
                          backgroundColor: state.muted
                              ? scheme.error.withValues(alpha: 0.14)
                              : scheme.surfaceContainerHighest.withValues(
                                  alpha: 0.7,
                                ),
                          foregroundColor: state.muted
                              ? scheme.error
                              : scheme.onSurfaceVariant,
                          shape: const CircleBorder(),
                          fixedSize: const Size.square(30),
                          minimumSize: Size.zero,
                          padding: EdgeInsets.zero,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        icon: Icon(
                          state.muted
                              ? Symbols.mic_off_rounded
                              : Symbols.mic_none_rounded,
                          size: 16,
                        ),
                      ),
                    ),
                    Tooltip(
                      message: context.tr('End Voice mode (Esc)'),
                      child: FilledButton.tonalIcon(
                        key: const ValueKey('btn_voice_mode_end'),
                        onPressed: isStopping ? null : controller.stopVoiceMode,
                        style: FilledButton.styleFrom(
                          backgroundColor: scheme.error.withValues(alpha: 0.14),
                          foregroundColor: scheme.error,
                          shape: const StadiumBorder(),
                          elevation: 0,
                          shadowColor: Colors.transparent,
                          minimumSize: const Size(0, 30),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 11,
                            vertical: 0,
                          ),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          textStyle: textTheme.labelMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        icon: const Icon(Symbols.close_rounded, size: 15),
                        label: Text(context.tr('End')),
                      ),
                    ),
                  ],
                ),
              ],
            ),
            if (activeCaption.isNotEmpty) ...[
              const SizedBox(height: 6),
              Padding(
                padding: const EdgeInsets.only(left: 37, right: 4, bottom: 2),
                child: Text(
                  activeCaption,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: textTheme.bodySmall?.copyWith(
                    color: captionIsAgent
                        ? scheme.onSurface
                        : scheme.onSurfaceVariant,
                    height: 1.35,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildError(BuildContext context, String error) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return Material(
      key: const ValueKey('voice_mode_error_bar'),
      color: scheme.error.withValues(alpha: 0.12),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: scheme.error.withValues(alpha: 0.35)),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Icon(Symbols.error_rounded, size: 16, color: scheme.error),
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
              tooltip: context.tr('Dismiss Voice mode error'),
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.all(4),
              constraints: const BoxConstraints(),
              onPressed: controller.dismissVoiceModeError,
              icon: Icon(
                Symbols.close_rounded,
                size: 14,
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _VoiceModeOrbBars extends StatelessWidget {
  const _VoiceModeOrbBars({
    required this.level,
    required this.color,
    required this.muted,
    required this.reduceMotion,
  });

  final double level;
  final Color color;
  final bool muted;
  final bool reduceMotion;

  static const _weights = [0.55, 1.0, 0.78, 0.45];

  @override
  Widget build(BuildContext context) {
    final clamped = muted ? 0.0 : level.clamp(0.0, 1.0);
    final duration = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 95);
    return SizedBox(
      height: 14,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.center,
        spacing: 2,
        children: [
          for (var i = 0; i < _weights.length; i++)
            AnimatedContainer(
              duration: duration,
              curve: Curves.easeOutCubic,
              width: 2.4,
              height: muted
                  ? 3.0
                  : reduceMotion
                  ? 4.0 + 7.5 * _weights[i]
                  : (3.5 + clamped * 10.5 * _weights[i]).clamp(3.5, 14.0),
              decoration: BoxDecoration(
                color: color,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
        ],
      ),
    );
  }
}
