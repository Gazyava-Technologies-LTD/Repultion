import 'package:material_ui/material_ui.dart';

import '../../theme.dart' show kCodeFontFamily;

import '../diff/line.dart' show clearDiffHighlightCache;
import 'tokens.dart';

class _SyntaxPalette {
  const _SyntaxPalette({
    required this.plain,
    required this.keyword,
    required this.typeName,
    required this.string,
    required this.comment,
    required this.number,
    required this.preprocessor,
    required this.functionName,
  });

  final Color plain;
  final Color keyword;
  final Color typeName;
  final Color string;
  final Color comment;
  final Color number;
  final Color preprocessor;
  final Color functionName;

  static _SyntaxPalette of(Brightness brightness) {
    if (brightness == Brightness.dark) {
      return const _SyntaxPalette(
        plain: Color(0xFFD4D4D4),
        keyword: Color(0xFF569CD6),
        typeName: Color(0xFF4EC9B0),
        string: Color(0xFFCE9178),
        comment: Color(0xFF6A9955),
        number: Color(0xFFB5CEA8),
        preprocessor: Color(0xFFC586C0),
        functionName: Color(0xFFDCDCAA),
      );
    }
    return const _SyntaxPalette(
      plain: Color(0xFF1F2328),
      keyword: Color(0xFF0000FF),
      typeName: Color(0xFF206B81),
      string: Color(0xFFA31515),
      comment: Color(0xFF007000),
      number: Color(0xFF08744C),
      preprocessor: Color(0xFFAF00DB),
      functionName: Color(0xFF795E26),
    );
  }
}

final _syntaxLineCache = <String, ({List<TextSpan> spans, int bytes})>{};
const _syntaxLineCacheMaxEntries = 2048;
const _syntaxLineCacheMaxBytes = 2 * 1024 * 1024;
var _syntaxLineCacheBytes = 0;

void clearSyntaxLineCache() {
  _syntaxLineCache.clear();
  _syntaxLineCacheBytes = 0;
  clearDiffHighlightCache();
}

@visibleForTesting
int get syntaxLineCacheEntryCount => _syntaxLineCache.length;

@visibleForTesting
int get syntaxLineCacheBytes => _syntaxLineCacheBytes;

var _debugHighlightLineTokenizeCount = 0;

@visibleForTesting
int get debugHighlightLineTokenizeCount => _debugHighlightLineTokenizeCount;

@visibleForTesting
void resetDebugHighlightLineTokenizeCount() {
  _debugHighlightLineTokenizeCount = 0;
}

/// Cached version of [highlightCodeLine] keyed by line, language, brightness,
/// and font size so scrolling/hovering/resizing performs zero regex work.
List<TextSpan> highlightCodeLineCached(
  String line, {
  required Brightness brightness,
  required TextStyle baseStyle,
  String language = '',
}) {
  if (line.isEmpty) {
    return [TextSpan(text: '', style: baseStyle)];
  }
  if (line.length > 512) {
    return highlightCodeLine(
      line,
      brightness: brightness,
      baseStyle: baseStyle,
      language: language,
    );
  }
  final key =
      '${brightness.index}|${baseStyle.fontSize?.toStringAsFixed(1) ?? ''}|$language|$line';
  final cached = _syntaxLineCache.remove(key);
  if (cached != null) {
    _syntaxLineCache[key] = cached;
    return cached.spans;
  }
  final spans = highlightCodeLine(
    line,
    brightness: brightness,
    baseStyle: baseStyle,
    language: language,
  );
  final bytes = spans.fold(
    64 + 2 * key.length,
    (total, span) => total + 128 + 2 * (span.text?.length ?? 0),
  );
  if (bytes <= _syntaxLineCacheMaxBytes) {
    while (_syntaxLineCache.length >= _syntaxLineCacheMaxEntries ||
        _syntaxLineCacheBytes + bytes > _syntaxLineCacheMaxBytes) {
      final oldest = _syntaxLineCache.remove(_syntaxLineCache.keys.first)!;
      _syntaxLineCacheBytes -= oldest.bytes;
    }
    _syntaxLineCache[key] = (spans: spans, bytes: bytes);
    _syntaxLineCacheBytes += bytes;
  }
  return spans;
}

const int kMaxHighlightLineLength = 2048;

/// Highlights a single line of source code into colored [TextSpan]s.
List<TextSpan> highlightCodeLine(
  String line, {
  required Brightness brightness,
  TextStyle? baseStyle,
  String language = '',
}) {
  final pal = _SyntaxPalette.of(brightness);
  final style = (baseStyle ?? const TextStyle(fontFamily: kCodeFontFamily)).copyWith(
    color: pal.plain,
  );
  if (line.isEmpty) return [TextSpan(text: '', style: style)];
  if (line.length > kMaxHighlightLineLength) {
    return [TextSpan(text: line, style: style)];
  }
  _debugHighlightLineTokenizeCount++;

  final lowerLang = language.toLowerCase();
  if (lowerLang == 'text' ||
      lowerLang == 'txt' ||
      lowerLang == 'plaintext' ||
      lowerLang == 'plain' ||
      lowerLang == 'log') {
    return [TextSpan(text: line, style: style)];
  }
  if (lowerLang == 'markdown' || lowerLang == 'md') {
    return _highlightMarkdownLine(line, style: style, pal: pal);
  }

  final trimmed = line.trimLeft();
  // Full-line comments for Python/Shell/YAML/CMake or C block comment continuations.
  if (trimmed.startsWith('//') ||
      trimmed.startsWith('/*') ||
      trimmed.startsWith('* ') ||
      trimmed == '*' ||
      trimmed.startsWith('*/') ||
      ((lowerLang == 'python' ||
              lowerLang == 'py' ||
              lowerLang == 'yaml' ||
              lowerLang == 'yml' ||
              lowerLang == 'sh' ||
              lowerLang == 'bash' ||
              lowerLang == 'powershell' ||
              lowerLang == 'ps1') &&
          trimmed.startsWith('#'))) {
    return [TextSpan(text: line, style: style.copyWith(color: pal.comment))];
  }

  final spans = <TextSpan>[];
  var cursor = 0;
  for (final m in kTokenRe.allMatches(line)) {
    if (m.start > cursor) {
      spans.add(TextSpan(text: line.substring(cursor, m.start), style: style));
    }
    final tok = m.group(0)!;
    Color color = pal.plain;

    if (tok.startsWith('//')) {
      color = pal.comment;
    } else if (tok.startsWith('#') || tok.startsWith('@')) {
      color = pal.preprocessor;
    } else if (tok.startsWith('"') || tok.startsWith("'")) {
      color = pal.string;
    } else if (kNumberRe.hasMatch(tok)) {
      color = pal.number;
    } else if (kKeywords.contains(tok)) {
      color = pal.keyword;
    } else if (m.end < line.length && line[m.end] == '(') {
      color = pal.functionName;
    } else if (tok.length > 1 &&
        tok[0] == tok[0].toUpperCase() &&
        tok[0] != tok[0].toLowerCase()) {
      color = pal.typeName;
    }

    spans.add(TextSpan(text: tok, style: style.copyWith(color: color)));
    cursor = m.end;
  }

  if (cursor < line.length) {
    spans.add(TextSpan(text: line.substring(cursor), style: style));
  }
  return spans;
}

final _mdRawTokenRe = RegExp(
  r'`[^`]+`|\*\*[^*]+\*\*|\[[^\]]+\]\([^)]+\)',
);

List<TextSpan> _highlightMarkdownLine(
  String line, {
  required TextStyle style,
  required _SyntaxPalette pal,
}) {
  final trimmed = line.trimLeft();
  if (trimmed.startsWith('#')) {
    return [
      TextSpan(
        text: line,
        style: style.copyWith(color: pal.keyword, fontWeight: FontWeight.w600),
      ),
    ];
  }
  if (trimmed.startsWith('>')) {
    return [TextSpan(text: line, style: style.copyWith(color: pal.comment))];
  }
  final spans = <TextSpan>[];
  var cursor = 0;
  final bulletMatch = RegExp(r'^(\s*(?:[-*+]|\d+[.)])\s+)').firstMatch(line);
  if (bulletMatch != null) {
    spans.add(
      TextSpan(
        text: bulletMatch.group(1),
        style: style.copyWith(color: pal.preprocessor),
      ),
    );
    cursor = bulletMatch.end;
  }
  for (final m in _mdRawTokenRe.allMatches(line, cursor)) {
    if (m.start > cursor) {
      spans.add(TextSpan(text: line.substring(cursor, m.start), style: style));
    }
    final tok = m.group(0)!;
    final Color color;
    FontWeight? weight;
    if (tok.startsWith('`')) {
      color = pal.string;
    } else if (tok.startsWith('**')) {
      color = pal.plain;
      weight = FontWeight.w600;
    } else {
      color = pal.typeName;
    }
    spans.add(
      TextSpan(
        text: tok,
        style: style.copyWith(color: color, fontWeight: weight),
      ),
    );
    cursor = m.end;
  }
  if (cursor < line.length) {
    spans.add(TextSpan(text: line.substring(cursor), style: style));
  }
  return spans;
}

/// Highlights a multi-line code snippet into a single [TextSpan] tree.
TextSpan highlightCodeBlock(
  String code, {
  required Brightness brightness,
  required TextStyle baseStyle,
  String language = '',
}) {
  final lines = code.split('\n');
  final children = <TextSpan>[];
  for (var i = 0; i < lines.length; i++) {
    children.addAll(
      highlightCodeLine(
        lines[i],
        brightness: brightness,
        baseStyle: baseStyle,
        language: language,
      ),
    );
    if (i + 1 < lines.length) {
      children.add(TextSpan(text: '\n', style: baseStyle));
    }
  }
  return TextSpan(style: baseStyle, children: children);
}

String languageFromPath(String path) {
  final lower = path.toLowerCase();
  if (lower.endsWith('.dart')) return 'dart';
  if (lower.endsWith('.rs')) return 'rust';
  if (lower.endsWith('.cpp') ||
      lower.endsWith('.cc') ||
      lower.endsWith('.h') ||
      lower.endsWith('.hpp') ||
      lower.endsWith('.c')) {
    return 'cpp';
  }
  if (lower.endsWith('.cs')) return 'csharp';
  if (lower.endsWith('.py')) return 'python';
  if (lower.endsWith('.ts') || lower.endsWith('.tsx')) return 'ts';
  if (lower.endsWith('.js') || lower.endsWith('.jsx')) return 'js';
  if (lower.endsWith('.json')) return 'json';
  if (lower.endsWith('.yaml') || lower.endsWith('.yml')) return 'yaml';
  if (lower.endsWith('.ps1')) return 'ps1';
  if (lower.endsWith('.sh') || lower.endsWith('.bash')) return 'sh';
  return '';
}
