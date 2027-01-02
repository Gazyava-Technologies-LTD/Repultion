part of '../markdown_view.dart';

const _inlineLinkPartLimit = 2048;
final _inlineWhitespace = RegExp(r'\s');
final _inlineFormatting = RegExp(
  r'`([^`\n]+)`|\*\*((?:(?!\*\*).)+)\*\*|~~((?:(?!~~).)+)~~|\*([^*\n]+)\*',
);
final _inlineHtmlSubSup = RegExp(
  r'<(sub|sup)>([\s\S]*?)</\1>',
  caseSensitive: false,
);

@visibleForTesting
List<InlineSpan> parseInlineForTest(String text) =>
    _parseInline(text, null, const TextStyle());

typedef _InlineLinkBounds = ({int labelEnd, int targetEnd});

Map<int, _InlineLinkBounds> _scanInlineLinks(String text) {
  final links = <int, _InlineLinkBounds>{};
  if (!text.contains('[')) return links;

  // Scanning backwards gives each opening bracket its matching closing bracket
  // on the same line while supporting balanced inner `[...]` pairs inside link
  // labels (for example `[13. Poppy - new way out [E].flac](file:///...)`).
  final parentheses = <int>[];
  var matchedParenthesis = -1;
  var labelEnd = -1;
  var targetEnd = -1;
  var innerBracketDepth = 0;
  for (var i = text.length - 1; i >= 0; i--) {
    switch (text.codeUnitAt(i)) {
      case 0x29: // )
        parentheses.add(i);
      case 0x28: // (
        matchedParenthesis = parentheses.isEmpty
            ? -1
            : parentheses.removeLast();
      case 0x5d: // ]
        final nextIsParen =
            i + 1 < text.length &&
            text.codeUnitAt(i + 1) == 0x28 &&
            matchedParenthesis > i + 2;
        if (nextIsParen) {
          labelEnd = i;
          targetEnd = matchedParenthesis;
          innerBracketDepth = 0;
        } else if (labelEnd != -1) {
          innerBracketDepth++;
        }
      case 0x5b: // [
        if (innerBracketDepth > 0) {
          innerBracketDepth--;
        } else if (labelEnd != -1) {
          final labelLength = labelEnd - i - 1;
          final targetLength = targetEnd - labelEnd - 2;
          if (labelLength > 0 &&
              labelLength <= _inlineLinkPartLimit &&
              targetLength > 0 &&
              targetLength <= _inlineLinkPartLimit) {
            links[i] = (labelEnd: labelEnd, targetEnd: targetEnd);
          }
          labelEnd = -1;
          targetEnd = -1;
        }
      case 0x0a || 0x0d || 0x2028 || 0x2029:
        labelEnd = -1;
        targetEnd = -1;
        innerBracketDepth = 0;
        parentheses.clear();
      default:
        if (parentheses.isNotEmpty &&
            _inlineWhitespace.matchAsPrefix(text, i) != null) {
          parentheses.clear();
        }
    }
  }
  return links;
}

typedef _InlineMathBounds = ({int contentStart, int contentEnd, int end});

Map<int, _InlineMathBounds> _scanInlineMath(
  String text,
  Map<int, _InlineLinkBounds> links,
) {
  if (!text.contains(r'$') && !text.contains(r'\(')) return const {};
  final math = <int, _InlineMathBounds>{};
  var nextParenClose = -2;
  var nextNewline = -2;
  var failedDollarLineEnd = -1;
  var offset = 0;

  while (offset < text.length) {
    final link = links[offset];
    if (link != null) {
      offset = link.targetEnd + 1;
      continue;
    }
    final cu = text.codeUnitAt(offset);
    if (cu == 0x60) {
      final code = _inlineFormatting.matchAsPrefix(text, offset);
      offset = code?.end ?? offset + 1;
      continue;
    }
    if (cu == 0x5c && offset + 1 < text.length) {
      if (nextParenClose != -1 && text.codeUnitAt(offset + 1) == 0x28) {
        final searchFrom = offset + 2;
        if (nextParenClose < searchFrom) {
          nextParenClose = text.indexOf(r'\)', searchFrom);
        }
        if (nextParenClose == -1) {
          offset += 2;
          continue;
        }
        if (nextNewline != -1 && nextNewline < searchFrom) {
          nextNewline = text.indexOf('\n', searchFrom);
        }
        if (nextNewline == -1 || nextNewline > nextParenClose) {
          final inner = text.substring(searchFrom, nextParenClose).trim();
          if (inner.isNotEmpty) {
            math[offset] = (
              contentStart: searchFrom,
              contentEnd: nextParenClose,
              end: nextParenClose + 2,
            );
            offset = nextParenClose + 2;
            continue;
          }
        }
      }
      offset += 2;
      continue;
    }
    if (cu == 0x24 && offset >= failedDollarLineEnd) {
      final prevIsDollar = offset > 0 && text.codeUnitAt(offset - 1) == 0x24;
      final next = offset + 1 < text.length ? text.codeUnitAt(offset + 1) : -1;
      final nextInvalid =
          next == -1 ||
          next == 0x24 ||
          next == 0x20 ||
          next == 0x09 ||
          next == 0x0a ||
          next == 0x0d;
      if (!prevIsDollar && !nextInvalid) {
        var scan = offset + 1;
        var close = -1;
        while (scan < text.length) {
          final s = text.codeUnitAt(scan);
          if (s == 0x0a || s == 0x0d) break;
          if (s == 0x5c && scan + 1 < text.length) {
            scan += 2;
            continue;
          }
          if (s == 0x24) {
            final before = text.codeUnitAt(scan - 1);
            final after = scan + 1 < text.length ? text.codeUnitAt(scan + 1) : -1;
            final beforeSpace = before == 0x20 || before == 0x09;
            final afterDigit = after >= 0x30 && after <= 0x39;
            final afterDollar = after == 0x24;
            if (scan > offset + 1 &&
                !beforeSpace &&
                !afterDigit &&
                !afterDollar) {
              close = scan;
              break;
            }
          }
          scan++;
        }
        if (close != -1) {
          final inner = text.substring(offset + 1, close).trim();
          if (inner.isNotEmpty) {
            math[offset] = (
              contentStart: offset + 1,
              contentEnd: close,
              end: close + 1,
            );
            offset = close + 1;
            continue;
          }
        } else {
          failedDollarLineEnd = scan;
        }
      }
    }
    offset++;
  }
  return math;
}

String _maskLinksAndMathForFormatting(
  String text,
  Map<int, _InlineLinkBounds> links,
  Map<int, _InlineMathBounds> mathSpans,
) {
  if (links.isEmpty && mathSpans.isEmpty) return text;

  // Keep the original offsets while hiding delimiters inside whole link/math tokens.
  // Inline code consumes its contents before a later link or math start can match.
  final masked = StringBuffer();
  var last = 0;
  var offset = 0;
  while (offset < text.length) {
    final link = links[offset];
    if (link != null) {
      final end = link.targetEnd + 1;
      masked
        ..write(text.substring(last, offset))
        ..write('x' * (end - offset));
      last = offset = end;
      continue;
    }
    final math = mathSpans[offset];
    if (math != null) {
      masked
        ..write(text.substring(last, offset))
        ..write('x' * (math.end - offset));
      last = offset = math.end;
      continue;
    }
    final code = text.codeUnitAt(offset) == 0x60
        ? _inlineFormatting.matchAsPrefix(text, offset)
        : null;
    offset = code?.end ?? offset + 1;
  }
  if (last == 0) return text;
  masked.write(text.substring(last));
  return masked.toString();
}

List<InlineSpan> _parseInline(
  String text,
  TextStyle? base,
  TextStyle codeStyle, {
  Map<(String, String), int>? linkOccurrences,
}) {
  final occurrences = linkOccurrences ?? <(String, String), int>{};
  final spans = <InlineSpan>[];
  final links = _scanInlineLinks(text);
  final mathSpans = _scanInlineMath(text, links);
  final formattingText = _maskLinksAndMathForFormatting(text, links, mathSpans);
  var last = 0;
  var offset = 0;

  while (offset < text.length) {
    final link = links[offset];
    final math = link == null ? mathSpans[offset] : null;
    final formatting = (link == null && math == null)
        ? switch (text.codeUnitAt(offset)) {
            0x60 => _inlineFormatting.matchAsPrefix(text, offset),
            0x2a || 0x7e => _inlineFormatting.matchAsPrefix(
              formattingText,
              offset,
            ),
            0x3c => _inlineHtmlSubSup.matchAsPrefix(formattingText, offset),
            _ => null,
          }
        : null;
    var isEscapedPipe = false;
    if (link == null &&
        math == null &&
        text.codeUnitAt(offset) == 0x5c &&
        offset + 1 < text.length &&
        text.codeUnitAt(offset + 1) == 0x7c) {
      var backslashes = 0;
      for (var i = offset; i >= 0 && text.codeUnitAt(i) == 0x5c; i--) {
        backslashes++;
      }
      isEscapedPipe = backslashes.isOdd;
    }
    if (link == null && math == null && formatting == null && !isEscapedPipe) {
      offset++;
      continue;
    }
    if (offset > last) {
      spans.add(TextSpan(text: text.substring(last, offset), style: base));
    }

    if (isEscapedPipe) {
      spans.add(TextSpan(text: '|', style: base));
      offset += 2;
    } else if (math != null) {
      final expr = text.substring(math.contentStart, math.contentEnd).trim();
      spans.add(
        WidgetSpan(
          alignment: PlaceholderAlignment.middle,
          child: InlineLatexMathView(
            source: expr,
            fontSize: base?.fontSize ?? 14,
          ),
        ),
      );
      offset = math.end;
    } else if (link != null) {
      final label = text.substring(offset + 1, link.labelEnd);
      final target = text.substring(link.labelEnd + 2, link.targetEnd);
      final occKey = (target, label);
      final occurrence = occurrences[occKey] ?? 0;
      occurrences[occKey] = occurrence + 1;
      final isPillTarget =
          target.startsWith('customization://') ||
          target.startsWith('sidecar://') ||
          target.startsWith('conversation://');
      spans.add(
        WidgetSpan(
          alignment: isPillTarget
              ? PlaceholderAlignment.middle
              : PlaceholderAlignment.baseline,
          baseline: isPillTarget ? null : TextBaseline.alphabetic,
          child: _MarkdownLink(
            label,
            target,
            base,
            key: ValueKey<(String, String, int)>((target, label, occurrence)),
          ),
        ),
      );
      offset = link.targetEnd + 1;
    } else {
      final match = formatting!;
      if (identical(match.pattern, _inlineHtmlSubSup)) {
        final tag = match.group(1)!.toLowerCase();
        final openLen = tag.length + 2; // <sub> / <sup>
        final closeLen = tag.length + 3; // </sub> / </sup>
        final inner = text.substring(offset + openLen, match.end - closeLen);
        final style = base ?? const TextStyle();
        final baseSize = style.fontSize ?? 14.0;
        final isSub = tag == 'sub';
        final scaledSize = (baseSize * (isSub ? 0.84 : 0.78)).clamp(10.0, 14.0);
        final subStyle = style.copyWith(
          fontSize: scaledSize,
          color: isSub ? style.color?.withValues(alpha: 0.78) : style.color,
        );
        final subCodeSize =
            ((codeStyle.fontSize ?? 12.0) * 0.86).clamp(10.0, 14.0);
        spans.addAll(
          _parseInline(
            inner,
            subStyle,
            codeStyle.copyWith(fontSize: subCodeSize),
            linkOccurrences: occurrences,
          ),
        );
      } else {
        final code = match.group(1);
        if (code != null) {
          final style = codeStyle.copyWith(
            fontWeight: base?.fontWeight ?? FontWeight.w500,
          );
          spans.add(TextSpan(text: code, style: base?.merge(style) ?? style));
        } else {
          final style = base ?? const TextStyle();
          if (match.group(2) != null) {
            spans.addAll(
              _parseInline(
                text.substring(offset + 2, match.end - 2),
                style.copyWith(fontWeight: FontWeight.w700),
                codeStyle,
                linkOccurrences: occurrences,
              ),
            );
          } else if (match.group(3) != null) {
            spans.addAll(
              _parseInline(
                text.substring(offset + 2, match.end - 2),
                style.copyWith(decoration: TextDecoration.lineThrough),
                codeStyle,
                linkOccurrences: occurrences,
              ),
            );
          } else {
            spans.addAll(
              _parseInline(
                text.substring(offset + 1, match.end - 1),
                style.copyWith(fontStyle: FontStyle.italic),
                codeStyle,
                linkOccurrences: occurrences,
              ),
            );
          }
        }
      }
      offset = match.end;
    }
    last = offset;
  }

  if (last < text.length) {
    spans.add(TextSpan(text: text.substring(last), style: base));
  }
  return spans;
}

