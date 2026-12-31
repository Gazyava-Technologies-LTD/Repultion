import '../../../l10n/strings.dart';
import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';
import 'voice_controls.dart';

/// Single UTF-16 object-replacement character used inside the composer
/// [TextEditingValue.text] for each inline `/btw` conversation mention chip so
/// cursor navigation, selection, backspace deletion, and IME stay strictly 1:1.
const String kConversationMentionPlaceholder = '\uFFFC';

/// Matches serialized conversation mentions `@[Title](conversation://<id>)`.
final RegExp kConversationMentionPattern = RegExp(
  r'@\[([^\]]+)\]\(conversation://([^)\s]+)\)',
);

class InlineConversationMention {
  const InlineConversationMention({
    required this.cascadeId,
    required this.title,
  });

  final String cascadeId;
  final String title;

  String get serialized => '@[$title](conversation://$cascadeId)';
}

/// Antigravity 2.0 1:1 inline chip for inserted `/btw` side questions:
/// `[icon] Title "Answer snippet…"` inside a compact tinted pill.
class InlineSideQuestionMentionChip extends StatelessWidget {
  const InlineSideQuestionMentionChip({
    super.key,
    required this.title,
    this.snippet = '',
    this.onTap,
  });

  final String title;
  final String snippet;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final baseStyle = Theme.of(context).textTheme.bodySmall?.copyWith(
      fontSize: 12.5,
      height: 1.25,
    );
    final pill = ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 340),
      child: Container(
        margin: const EdgeInsets.symmetric(horizontal: 1),
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        decoration: BoxDecoration(
          color: scheme.primary.withValues(alpha: 0.13),
          borderRadius: BorderRadius.circular(6),
          border: Border.all(
            color: scheme.primary.withValues(alpha: 0.28),
            width: 0.75,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Symbols.add_comment_rounded,
              size: 13,
              color: scheme.primary,
            ),
            const SizedBox(width: 4),
            Flexible(
              child: Text.rich(
                TextSpan(
                  children: [
                    TextSpan(
                      text: title,
                      style: baseStyle?.copyWith(
                        color: scheme.primary,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    if (snippet.isNotEmpty)
                      TextSpan(
                        text: ' "$snippet"',
                        style: baseStyle?.copyWith(
                          color: scheme.onSurfaceVariant,
                          fontWeight: FontWeight.w400,
                        ),
                      ),
                  ],
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
      ),
    );
    if (onTap == null) return pill;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(onTap: onTap, child: pill),
    );
  }
}

/// TextEditingController that renders recognized slash commands (e.g. `/goal`,
/// `/plan`, `/btw`) with their inline icon AND renders inserted `/btw`
/// conversation mentions (`@[Title](conversation://<id>)`) as 1-code-unit
/// Antigravity 2.0 inline chips so cursor offsets, selection, backspace, and
/// IME stay strictly 1:1.
class ComposerTextEditingController extends TextEditingController {
  ComposerTextEditingController({
    required this.resolveCommandIcon,
    this.resolveConversationChip,
  });

  final IconData? Function(String slashTokenLower) resolveCommandIcon;
  final ({String title, String snippet}) Function(
    String cascadeId,
    String fallbackTitle,
  )?
  resolveConversationChip;

  final List<InlineConversationMention> _mentions = [];

  static final RegExp _slashTokenPattern = RegExp(
    r'(?:^|\s)(/([a-zA-Z0-9_:-]+))(?=\s|$)',
  );

  List<InlineConversationMention> get mentions => List.unmodifiable(_mentions);

  /// Reconstructs the serialized wire/draft string with `@[Title](conversation://<id>)`.
  String get serializedText {
    final text = value.text;
    if (_mentions.isEmpty || !text.contains(kConversationMentionPlaceholder)) {
      return text;
    }
    final buf = StringBuffer();
    var mentionIdx = 0;
    for (var i = 0; i < text.length; i++) {
      if (text.codeUnitAt(i) == 0xFFFC && mentionIdx < _mentions.length) {
        buf.write(_mentions[mentionIdx++].serialized);
      } else {
        buf.writeCharCode(text.codeUnitAt(i));
      }
    }
    return buf.toString();
  }

  /// Sets the composer content from a serialized draft string, collapsing any
  /// `@[Title](conversation://<id>)` tokens into 1-char inline chip placeholders.
  void setSerializedText(String rawText, {TextSelection? selection}) {
    final parsed = _parseMentions(rawText);
    _mentions
      ..clear()
      ..addAll(parsed.mentions);
    final sel = selection != null &&
            selection.isValid &&
            selection.start <= parsed.displayText.length &&
            selection.end <= parsed.displayText.length
        ? selection
        : TextSelection.collapsed(offset: parsed.displayText.length);
    super.value = TextEditingValue(text: parsed.displayText, selection: sel);
  }

  static ({String displayText, List<InlineConversationMention> mentions})
  _parseMentions(String raw) {
    if (!raw.contains('](conversation://')) {
      return (displayText: raw, mentions: const []);
    }
    final matches = kConversationMentionPattern.allMatches(raw).toList();
    if (matches.isEmpty) return (displayText: raw, mentions: const []);
    final buf = StringBuffer();
    final mentions = <InlineConversationMention>[];
    var cursor = 0;
    for (final m in matches) {
      if (m.start > cursor) {
        buf.write(raw.substring(cursor, m.start));
      }
      buf.write(kConversationMentionPlaceholder);
      mentions.add(
        InlineConversationMention(
          cascadeId: m.group(2)!.trim(),
          title: m.group(1)!.trim(),
        ),
      );
      cursor = m.end;
    }
    if (cursor < raw.length) {
      buf.write(raw.substring(cursor));
    }
    return (displayText: buf.toString(), mentions: mentions);
  }

  static int _countPlaceholders(String s, int start, int end) {
    var count = 0;
    for (var i = start; i < end; i++) {
      if (s.codeUnitAt(i) == 0xFFFC) count++;
    }
    return count;
  }

  @override
  set value(TextEditingValue newValue) {
    final oldText = super.value.text;
    var nextText = newValue.text;
    var nextSelection = newValue.selection;
    var nextComposing = newValue.composing;

    if (oldText != nextText) {
      // Compute common prefix/suffix to keep existing mentions aligned across edits.
      var prefix = 0;
      final minLen = oldText.length < nextText.length
          ? oldText.length
          : nextText.length;
      while (prefix < minLen &&
          oldText.codeUnitAt(prefix) == nextText.codeUnitAt(prefix)) {
        prefix++;
      }
      var suffix = 0;
      while (suffix < minLen - prefix &&
          oldText.codeUnitAt(oldText.length - 1 - suffix) ==
              nextText.codeUnitAt(nextText.length - 1 - suffix)) {
        suffix++;
      }

      final keepPrefix = _countPlaceholders(oldText, 0, prefix);
      final keepSuffix = _countPlaceholders(
        oldText,
        oldText.length - suffix,
        oldText.length,
      );
      final prefixMentions = _mentions.take(keepPrefix).toList();
      final suffixMentions = keepSuffix > 0 && keepSuffix <= _mentions.length
          ? _mentions.sublist(_mentions.length - keepSuffix)
          : const <InlineConversationMention>[];

      final insertedRaw = nextText.substring(prefix, nextText.length - suffix);
      final parsedInsert = _parseMentions(insertedRaw);
      if (parsedInsert.mentions.isNotEmpty) {
        final delta = insertedRaw.length - parsedInsert.displayText.length;
        nextText =
            '${nextText.substring(0, prefix)}${parsedInsert.displayText}${nextText.substring(nextText.length - suffix)}';
        int adjust(int offset) {
          if (offset < 0) return offset;
          if (offset <= prefix) return offset;
          if (offset >= newValue.text.length - suffix) {
            return (offset - delta).clamp(0, nextText.length);
          }
          return (prefix + parsedInsert.displayText.length).clamp(
            0,
            nextText.length,
          );
        }

        if (nextSelection.isValid) {
          nextSelection = TextSelection(
            baseOffset: adjust(nextSelection.baseOffset),
            extentOffset: adjust(nextSelection.extentOffset),
          );
        }
        nextComposing = TextRange.empty;
      }

      // If any stray \uFFFC remained in inserted text without metadata (e.g. copy/paste),
      // strip it so placeholder count stays strictly equal to _mentions.length.
      final middleMentions = parsedInsert.mentions;
      if (middleMentions.isEmpty &&
          insertedRaw.contains(kConversationMentionPlaceholder)) {
        final cleaned = insertedRaw.replaceAll(
          kConversationMentionPlaceholder,
          '',
        );
        final delta = insertedRaw.length - cleaned.length;
        nextText =
            '${nextText.substring(0, prefix)}$cleaned${nextText.substring(nextText.length - suffix)}';
        if (nextSelection.isValid) {
          nextSelection = TextSelection.collapsed(
            offset: (nextSelection.baseOffset - delta).clamp(
              0,
              nextText.length,
            ),
          );
        }
        nextComposing = TextRange.empty;
      }

      _mentions
        ..clear()
        ..addAll(prefixMentions)
        ..addAll(middleMentions)
        ..addAll(suffixMentions);
    }

    super.value = newValue.copyWith(
      text: nextText,
      selection: nextSelection,
      composing: nextComposing,
    );
  }

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    required bool withComposing,
  }) {
    final text = value.text;
    final hasMention =
        _mentions.isNotEmpty && text.contains(kConversationMentionPlaceholder);
    final hasSlash = text.contains('/');
    if (text.isEmpty ||
        (!hasMention && !hasSlash) ||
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
    var mentionIdx = 0;
    var replacedAny = false;

    void appendPlainWithSlash(String segment) {
      if (segment.isEmpty) return;
      if (!segment.contains('/')) {
        children.add(TextSpan(text: segment, style: style));
        return;
      }
      var segCursor = 0;
      for (final match in _slashTokenPattern.allMatches(segment)) {
        final token = match.group(1)!;
        final cmdName = match.group(2)!;
        final slashIndex = match.end - token.length;
        final icon = resolveCommandIcon(token.toLowerCase());
        if (icon == null) continue;

        replacedAny = true;
        if (slashIndex > segCursor) {
          children.add(
            TextSpan(
              text: segment.substring(segCursor, slashIndex),
              style: style,
            ),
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
        segCursor = match.end;
      }
      if (segCursor < segment.length) {
        children.add(TextSpan(text: segment.substring(segCursor), style: style));
      }
    }

    var cursor = 0;
    for (var i = 0; i < text.length; i++) {
      if (text.codeUnitAt(i) == 0xFFFC && mentionIdx < _mentions.length) {
        appendPlainWithSlash(text.substring(cursor, i));
        final m = _mentions[mentionIdx++];
        final resolved = resolveConversationChip?.call(m.cascadeId, m.title);
        final displayTitle = (resolved?.title.isNotEmpty == true)
            ? resolved!.title
            : m.title;
        final displaySnippet = resolved?.snippet ?? '';
        replacedAny = true;
        children.add(
          WidgetSpan(
            alignment: PlaceholderAlignment.middle,
            child: InlineSideQuestionMentionChip(
              title: displayTitle,
              snippet: displaySnippet,
            ),
          ),
        );
        cursor = i + 1;
      }
    }
    if (cursor < text.length) {
      appendPlainWithSlash(text.substring(cursor));
    }

    if (!replacedAny) {
      return super.buildTextSpan(
        context: context,
        style: style,
        withComposing: withComposing,
      );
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
    this.onSubmitImmediately,
    this.hasBackgroundWork = false,
    this.queuedCount = 0,
    this.blockedByFailedMessage = false,
    this.showVoiceModeButton = false,
    this.voiceModeActive = false,
    this.voiceModeEnabled = true,
    this.onToggleVoiceMode,
  });

  final bool generating;
  final bool hasContent;
  final bool sendImmediately;
  final bool useCtrlEnter;
  final VoidCallback onCancel;
  final VoidCallback? onSubmit;

  /// Bypasses the queue for this one message (secondary click / long press
  /// on the send button while the message would otherwise be queued).
  final VoidCallback? onSubmitImmediately;
  final bool hasBackgroundWork;
  final int queuedCount;
  final bool blockedByFailedMessage;
  final bool showVoiceModeButton;
  final bool voiceModeActive;
  final bool voiceModeEnabled;
  final VoidCallback? onToggleVoiceMode;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final shortcut = useCtrlEnter ? 'Ctrl+Enter' : 'Enter';
    final willQueue =
        !sendImmediately &&
        (generating ||
            hasBackgroundWork ||
            queuedCount > 0 ||
            blockedByFailedMessage);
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
        ? Symbols.schedule_send_rounded
        : (generating || willQueue)
        ? Symbols.arrow_upward_rounded
        : Symbols.arrow_forward_rounded;
    final useVoiceModeSlot =
        !generating && !hasContent && showVoiceModeButton && onToggleVoiceMode != null;

    final Widget child;
    if (generating && !hasContent) {
      child = Tooltip(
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
          child: const Icon(Symbols.stop_rounded, size: 18),
        ),
      );
    } else if (useVoiceModeSlot) {
      final activeBg = voiceModeActive
          ? scheme.error.withValues(alpha: 0.16)
          : scheme.onSurface;
      final activeFg = voiceModeActive ? scheme.error : scheme.surface;
      child = Tooltip(
        key: const ValueKey('btn_voice_mode'),
        message: voiceModeActive
            ? context.tr('Stop Voice mode')
            : voiceModeEnabled
            ? context.tr('Start Voice mode')
            : context.tr('Start server to use Voice mode'),
        child: FilledButton(
          onPressed: (voiceModeActive || voiceModeEnabled)
              ? onToggleVoiceMode
              : null,
          style: FilledButton.styleFrom(
            backgroundColor: activeBg,
            foregroundColor: activeFg,
            disabledBackgroundColor: scheme.onSurface.withValues(alpha: 0.12),
            disabledForegroundColor: scheme.onSurface.withValues(alpha: 0.38),
            shape: const CircleBorder(),
            elevation: 0,
            shadowColor: Colors.transparent,
            padding: EdgeInsets.zero,
            minimumSize: Size.zero,
            fixedSize: const Size.square(34),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            visualDensity: VisualDensity.standard,
          ),
          child: voiceModeActive
              ? const Icon(Symbols.stop_rounded, size: 18)
              : VoiceModeIcon(
                  color: voiceModeEnabled
                      ? activeFg
                      : scheme.onSurface.withValues(alpha: 0.38),
                  size: 20,
                ),
        ),
      );
    } else {
      final canSendNow =
          willQueue && hasContent && onSubmitImmediately != null;
      Future<void> showSendMenu(Offset globalPosition) async {
        final overlay =
            Overlay.of(context).context.findRenderObject() as RenderBox?;
        if (overlay == null) return;
        final choice = await showMenu<bool>(
          context: context,
          position: RelativeRect.fromRect(
            globalPosition & const Size(1, 1),
            Offset.zero & overlay.size,
          ),
          items: [
            PopupMenuItem<bool>(
              key: const ValueKey('btn_send_menu_queue'),
              value: false,
              child: Row(
                children: [
                  const Icon(Symbols.schedule_send_rounded, size: 18),
                  const SizedBox(width: 12),
                  Text(context.tr('Queue')),
                ],
              ),
            ),
            PopupMenuItem<bool>(
              key: const ValueKey('btn_send_menu_now'),
              value: true,
              child: Row(
                children: [
                  const Icon(Symbols.send_rounded, size: 18),
                  const SizedBox(width: 12),
                  Text(context.tr('Send immediately')),
                ],
              ),
            ),
          ],
        );
        if (choice == true) {
          onSubmitImmediately?.call();
        } else if (choice == false) {
          onSubmit?.call();
        }
      }

      final button = FilledButton(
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
      );
      child = Tooltip(
        key: buttonKey,
        message: tooltipMessage,
        child: canSendNow
            ? GestureDetector(
                onSecondaryTapUp: (d) => showSendMenu(d.globalPosition),
                onLongPressStart: (d) => showSendMenu(d.globalPosition),
                child: button,
              )
            : button,
      );
    }

    return AnimatedSwitcher(
      duration: MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : ExpressiveMotion.durationFast,
      switchInCurve: ExpressiveMotion.emphasizedDecelerate,
      switchOutCurve: ExpressiveMotion.emphasizedAccelerate,
      transitionBuilder: (c, anim) => ScaleTransition(
        scale: Tween<double>(begin: 0.82, end: 1.0).animate(anim),
        child: FadeTransition(opacity: anim, child: c),
      ),
      child: child,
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
