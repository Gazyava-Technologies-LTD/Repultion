import '../../../l10n/strings.dart';
import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';

/// TextEditingController that renders recognized slash commands (e.g. `/goal`,
/// `/plan`, `/btw`) with their inline icon directly inside the composer input,
/// replacing only the single `/` character with a 1-code-unit [WidgetSpan] so
/// cursor offsets, selection, copy/paste, and IME stay strictly 1:1.
class ComposerTextEditingController extends TextEditingController {
  ComposerTextEditingController({required this.resolveCommandIcon});

  final IconData? Function(String slashTokenLower) resolveCommandIcon;

  static final RegExp _slashTokenPattern = RegExp(
    r'(?:^|\s)(/([a-zA-Z0-9_:-]+))(?=\s|$)',
  );

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    required bool withComposing,
  }) {
    final text = value.text;
    if (text.isEmpty ||
        !text.contains('/') ||
        (withComposing &&
            value.isComposingRangeValid &&
            !value.composing.isCollapsed)) {
      return super.buildTextSpan(
        context: context,
        style: style,
        withComposing: withComposing,
      );
    }

    final scheme = Theme.of(context).colorScheme;
    final iconSize = (style?.fontSize ?? 14) + 1.5;
    final cmdStyle = (style ?? const TextStyle()).copyWith(
      fontWeight: FontWeight.w600,
      color: scheme.onSurface,
    );

    final children = <InlineSpan>[];
    var cursor = 0;
    var replacedAny = false;

    for (final match in _slashTokenPattern.allMatches(text)) {
      final token = match.group(1)!; // e.g. `/goal`
      final cmdName = match.group(2)!; // e.g. `goal`
      final slashIndex = match.end - token.length;
      final icon = resolveCommandIcon(token.toLowerCase());
      if (icon == null) continue;

      replacedAny = true;
      if (slashIndex > cursor) {
        children.add(
          TextSpan(text: text.substring(cursor, slashIndex), style: style),
        );
      }
      // Replace the single `/` char (length 1) with a WidgetSpan (length 1)
      // so UTF-16 character indices remain 1:1 with `value.text`.
      children.add(
        WidgetSpan(
          alignment: PlaceholderAlignment.middle,
          child: Padding(
            padding: const EdgeInsets.only(right: 3),
            child: Icon(
              icon,
              size: iconSize,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ),
      );
      children.add(TextSpan(text: cmdName, style: cmdStyle));
      cursor = match.end;
    }

    if (!replacedAny) {
      return super.buildTextSpan(
        context: context,
        style: style,
        withComposing: withComposing,
      );
    }

    if (cursor < text.length) {
      children.add(TextSpan(text: text.substring(cursor), style: style));
    }
    return TextSpan(style: style, children: children);
  }
}

class ComposerSendButton extends StatelessWidget {
  const ComposerSendButton({
    super.key,
    required this.generating,
    required this.hasContent,
    required this.sendImmediately,
    required this.useCtrlEnter,
    required this.onCancel,
    required this.onSubmit,
    this.queuedCount = 0,
    this.blockedByFailedMessage = false,
  });

  final bool generating;
  final bool hasContent;
  final bool sendImmediately;
  final bool useCtrlEnter;
  final VoidCallback onCancel;
  final VoidCallback? onSubmit;
  final int queuedCount;
  final bool blockedByFailedMessage;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final shortcut = useCtrlEnter ? 'Ctrl+Enter' : 'Enter';
    final willQueue =
        !sendImmediately &&
        (generating || queuedCount > 0 || blockedByFailedMessage);
    final blockedQueue = !sendImmediately && blockedByFailedMessage;
    final tooltipMessage = generating && sendImmediately
        ? context.tr('Send immediately ({0})', [shortcut])
        : blockedQueue
        ? context.tr('Queue message — blocked by failed message ({0})', [shortcut])
        : willQueue
        ? context.tr('Queue message ({0})', [shortcut])
        : context.tr('Send ({0})', [shortcut]);
    final buttonKey = willQueue || generating
        ? const ValueKey('btn_queue')
        : const ValueKey('btn_send');
    final buttonIcon = blockedQueue
        ? Icons.schedule_send_rounded
        : (generating || willQueue)
        ? Icons.arrow_upward_rounded
        : Icons.arrow_forward_rounded;
    return AnimatedSwitcher(
      duration: MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : ExpressiveMotion.durationFast,
      switchInCurve: ExpressiveMotion.emphasizedDecelerate,
      switchOutCurve: ExpressiveMotion.emphasizedAccelerate,
      transitionBuilder: (child, anim) => ScaleTransition(
        scale: Tween<double>(begin: 0.82, end: 1.0).animate(anim),
        child: FadeTransition(opacity: anim, child: child),
      ),
      child: (generating && !hasContent)
          ? Tooltip(
              key: const ValueKey('btn_stop'),
              message: context.tr('Stop generation'),
              child: FilledButton(
                onPressed: onCancel,
                style: FilledButton.styleFrom(
                  backgroundColor: scheme.error,
                  foregroundColor: scheme.onError,
                  shape: ExpressiveShape.border(ExpressiveShape.small),
                  padding: EdgeInsets.zero,
                  minimumSize: Size.zero,
                  fixedSize: const Size.square(34),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  visualDensity: VisualDensity.standard,
                ),
                child: const Icon(Icons.stop_rounded, size: 18),
              ),
            )
          : Tooltip(
              key: buttonKey,
              message: tooltipMessage,
              child: FilledButton(
                onPressed: hasContent ? onSubmit : null,
                style: FilledButton.styleFrom(
                  shape: ExpressiveShape.border(ExpressiveShape.small),
                  padding: EdgeInsets.zero,
                  minimumSize: Size.zero,
                  fixedSize: const Size.square(34),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  visualDensity: VisualDensity.standard,
                ),
                child: Icon(buttonIcon, size: 18),
              ),
            ),
    );
  }
}

class ComposerInput extends StatelessWidget {
  const ComposerInput({
    super.key,
    required this.controller,
    required this.focusNode,
    required this.enabled,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final style = Theme.of(context).textTheme.bodyMedium
        ?.copyWith(height: 1.45);
    return TextField(
      controller: controller,
      focusNode: focusNode,
      minLines: 1,
      maxLines: 6,
      enabled: enabled,
      style: style,
      decoration: InputDecoration(
        hintText: context.tr('Ask anything, @ to mention, / for actions'),
        hintStyle: style?.copyWith(color: scheme.onSurfaceVariant),
        hintMaxLines: 2,
        filled: false,
        border: InputBorder.none,
        enabledBorder: InputBorder.none,
        focusedBorder: InputBorder.none,
        disabledBorder: InputBorder.none,
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(vertical: 4),
      ),
    );
  }
}
