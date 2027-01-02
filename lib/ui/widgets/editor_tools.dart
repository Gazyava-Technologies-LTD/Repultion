import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import '../../l10n/strings.dart';
import '../design/design.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../core/diag_reporter.dart';
import '../../core/models.dart' show boundedImageCachePxForDpr;
import '../../core/services/git_process.dart';
import '../theme.dart' show kCodeFontFamily;
import 'code_syntax.dart';

/// Mirrors a file buffer update, preserving offsets when Save hides its BOM.
void syncFileEditorText(
  TextEditingController editor,
  String text, {
  required bool sameFile,
  bool preserveDirty = false,
}) {
  final value = editor.value;
  if (value.text == text) return;
  if (sameFile &&
      value.text.startsWith('\uFEFF') &&
      value.text.substring(1) == text) {
    int shift(int offset) => offset > 0 ? offset - 1 : offset;
    final selection = value.selection;
    final composing = value.composing;
    editor.value = value.copyWith(
      text: text,
      selection: selection.copyWith(
        baseOffset: shift(selection.baseOffset),
        extentOffset: shift(selection.extentOffset),
      ),
      composing: value.isComposingRangeValid
          ? TextRange(start: shift(composing.start), end: shift(composing.end))
          : TextRange.empty,
    );
    return;
  }
  if (sameFile && preserveDirty) return;
  editor.text = text;
}

// =============================================================================
// 1. Syntax-Highlighted CodeEditingController (Edit Mode + Auto-Indent/Pairs)
// =============================================================================

/// [TextEditingController] with live syntax highlighting, optional search match
/// highlighting, Tab indentation, auto-indent on Enter, and bracket auto-close.
class CodeEditingController extends TextEditingController {
  CodeEditingController({
    super.text,
    this.language = '',
    this.searchQuery = '',
    this.searchCaseSensitive = false,
    this.searchWholeWord = false,
  });

  String language;
  String searchQuery;
  bool searchCaseSensitive;
  bool searchWholeWord;

  static const int kMaxHighlightedDocumentLines = 10000;
  static const int kMaxHighlightedDocumentChars = 512 * 1024;

  (String, String, bool, bool)? _searchInput;
  _EditorSearchPattern? _searchPattern;
  String? _cachedText;
  String? _cachedLanguage;
  Brightness? _cachedBrightness;
  TextStyle? _cachedBaseStyle;
  List<String> _cachedLines = const [];
  List<List<TextSpan>> _cachedLineSpans = const [];
  bool _cachedDegraded = false;
  TextSpan? _syntaxSpan;
  (String, bool, bool, Color)? _highlightInput;
  TextSpan? _highlightedSpan;
  (TextSpan, TextRange)? _composingInput;
  TextSpan? _composingSpan;

  void clearRenderCache() {
    _searchInput = null;
    _searchPattern = null;
    _cachedText = null;
    _cachedLanguage = null;
    _cachedBrightness = null;
    _cachedBaseStyle = null;
    _cachedLines = const [];
    _cachedLineSpans = const [];
    _cachedDegraded = false;
    _syntaxSpan = null;
    _highlightInput = null;
    _highlightedSpan = null;
    _composingInput = null;
    _composingSpan = null;
  }

  @override
  void dispose() {
    clearRenderCache();
    super.dispose();
  }

  Pattern? get searchPattern => _currentSearchPattern;

  _EditorSearchPattern? get _currentSearchPattern {
    final input = (text, searchQuery, searchCaseSensitive, searchWholeWord);
    if (_searchInput != input) {
      _searchInput = input;
      _searchPattern = searchQuery.isEmpty
          ? null
          : _EditorSearchPattern(
              text,
              searchQuery,
              caseSensitive: searchCaseSensitive,
              wholeWord: searchWholeWord,
            );
    }
    return _searchPattern;
  }

  static const Map<String, String> _autoClosePairs = {
    '(': ')',
    '[': ']',
    '{': '}',
    '"': '"',
    "'": "'",
  };

  List<int> _selectedLineStarts(String t, TextSelection sel) {
    final starts = <int>[];
    var ls = _lineStart(t, sel.start);
    while (true) {
      starts.add(ls);
      if (sel.isCollapsed) break;
      final nl = t.indexOf('\n', ls);
      if (nl == -1 || nl + 1 >= sel.end) break;
      ls = nl + 1;
    }
    return starts;
  }

  /// Inserts 2 spaces at the current caret or indents all selected lines.
  void insertTab() {
    final sel = selection;
    final t = text;
    if (!sel.isValid || sel.start < 0 || sel.end > t.length) return;
    if (sel.isCollapsed) {
      final next = t.replaceRange(sel.start, sel.end, '  ');
      value = value.copyWith(
        text: next,
        selection: TextSelection.collapsed(offset: sel.start + 2),
        composing: TextRange.empty,
      );
      return;
    }
    final starts = _selectedLineStarts(t, sel);
    final buf = StringBuffer();
    var cursor = 0;
    for (final ls in starts) {
      buf.write(t.substring(cursor, ls));
      buf.write('  ');
      cursor = ls;
    }
    buf.write(t.substring(cursor));
    final next = buf.toString();
    final newStart = sel.start + 2;
    final newEnd = sel.end + 2 * starts.length;
    final reversed = sel.baseOffset > sel.extentOffset;
    value = value.copyWith(
      text: next,
      selection: TextSelection(
        baseOffset: reversed ? newEnd : newStart,
        extentOffset: reversed ? newStart : newEnd,
      ),
      composing: TextRange.empty,
    );
  }

  int _outdentCountAt(String t, int lineStart) {
    if (t.startsWith('  ', lineStart)) return 2;
    if (lineStart < t.length &&
        (t.codeUnitAt(lineStart) == 0x20 || t.codeUnitAt(lineStart) == 0x09)) {
      return 1;
    }
    return 0;
  }

  /// Removes up to 2 leading spaces (or 1 leading tab) from the current or
  /// selected lines.
  void outdent() {
    final sel = selection;
    final t = text;
    if (!sel.isValid || sel.start < 0 || sel.end > t.length) return;
    final starts = _selectedLineStarts(t, sel);
    final removes = <int>[
      for (final ls in starts) _outdentCountAt(t, ls),
    ];
    var totalRemoved = 0;
    for (final r in removes) {
      totalRemoved += r;
    }
    if (totalRemoved == 0) {
      if (value.composing.isValid) {
        value = value.copyWith(composing: TextRange.empty);
      }
      return;
    }

    final buf = StringBuffer();
    var cursor = 0;
    var removedBeforeStart = 0;
    var removedBeforeEnd = 0;
    for (var i = 0; i < starts.length; i++) {
      final ls = starts[i];
      final remove = removes[i];
      if (i == 0 && sel.start > ls) {
        removedBeforeStart = math.min(remove, sel.start - ls);
      }
      if (sel.end > ls) {
        removedBeforeEnd += math.min(remove, sel.end - ls);
      }
      buf.write(t.substring(cursor, ls));
      cursor = ls + remove;
    }
    buf.write(t.substring(cursor));
    final next = buf.toString();
    final newStart = sel.start - removedBeforeStart;
    final newEnd = math.max(newStart, sel.end - removedBeforeEnd);
    final reversed = sel.baseOffset > sel.extentOffset;
    value = value.copyWith(
      text: next,
      selection: sel.isCollapsed
          ? TextSelection.collapsed(offset: newStart)
          : TextSelection(
              baseOffset: reversed ? newEnd : newStart,
              extentOffset: reversed ? newStart : newEnd,
            ),
      composing: TextRange.empty,
    );
  }

  /// Inserts a newline preserving the current line's leading indentation
  /// (and adding +2 spaces after `{`, `:`, or `(`).
  void insertNewlineWithAutoIndent() {
    final sel = selection;
    final t = text;
    if (!sel.isValid || sel.start < 0 || sel.end > t.length) return;
    final lineStart = _lineStart(t, sel.start);
    final curLine = t.substring(lineStart, sel.start);
    final indentMatch = RegExp(r'^[\t ]*').firstMatch(curLine);
    var indent = indentMatch?.group(0) ?? '';
    final trimmed = curLine.trimRight();
    if (trimmed.endsWith('{') || trimmed.endsWith(':') || trimmed.endsWith('(')) {
      indent = '$indent  ';
    }
    final newline = t.contains('\r\n') ? '\r\n' : '\n';
    final insertion = '$newline$indent';
    final next = t.replaceRange(sel.start, sel.end, insertion);
    value = value.copyWith(
      text: next,
      selection: TextSelection.collapsed(offset: sel.start + insertion.length),
      composing: TextRange.empty,
    );
  }

  int _lineStart(String text, int offset) =>
      offset <= 0 ? 0 : text.lastIndexOf('\n', offset - 1) + 1;

  /// Auto-closes opening bracket/quote pairs (`(`, `[`, `{`, `"`, `'`).
  /// Returns true if handled.
  bool tryAutoClosePair(String ch) {
    final close = _autoClosePairs[ch];
    if (close == null) return false;
    final sel = selection;
    final t = text;
    if (!sel.isValid || sel.start < 0 || sel.end > t.length) return false;
    if (sel.isCollapsed) {
      final next = t.replaceRange(sel.start, sel.end, '$ch$close');
      value = value.copyWith(
        text: next,
        selection: TextSelection.collapsed(offset: sel.start + 1),
        composing: TextRange.empty,
      );
      return true;
    }
    final wrapped = '$ch${t.substring(sel.start, sel.end)}$close';
    final next = t.replaceRange(sel.start, sel.end, wrapped);
    final newStart = sel.start + 1;
    final newEnd = sel.end + 1;
    final reversed = sel.baseOffset > sel.extentOffset;
    value = value.copyWith(
      text: next,
      selection: TextSelection(
        baseOffset: reversed ? newEnd : newStart,
        extentOffset: reversed ? newStart : newEnd,
      ),
      composing: TextRange.empty,
    );
    return true;
  }

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    required bool withComposing,
  }) {
    final brightness = Theme.of(context).brightness;
    final baseStyle = (style ?? const TextStyle(fontFamily: kCodeFontFamily))
        .copyWith(fontFamily: kCodeFontFamily);
    if (_cachedText != text ||
        _cachedLanguage != language ||
        _cachedBrightness != brightness ||
        _cachedBaseStyle != baseStyle) {
      _rebuildSyntaxSpan(text, language, brightness, baseStyle);
      _highlightInput = null;
    }
    var span = _syntaxSpan!;
    final pattern = _currentSearchPattern;
    if (pattern != null) {
      final matchBg = Theme.of(context).colorScheme.primary
          .withValues(alpha: 0.32);
      final highlightInput = (
        searchQuery,
        searchCaseSensitive,
        searchWholeWord,
        matchBg,
      );
      if (_highlightInput != highlightInput) {
        _highlightInput = highlightInput;
        _highlightedSpan = TextSpan(
          style: baseStyle,
          children: _highlightSearchMatches(
            span.children!.cast<TextSpan>(),
            pattern.matches,
            matchBg,
          ),
        );
      }
      span = _highlightedSpan!;
    } else {
      _highlightInput = null;
      _highlightedSpan = null;
    }
    final composing = value.composing;
    if (!withComposing ||
        !value.isComposingRangeValid ||
        composing.isCollapsed) {
      _composingInput = null;
      _composingSpan = null;
      return span;
    }
    final composingInput = (span, composing);
    if (!identical(_composingInput?.$1, span) ||
        _composingInput?.$2 != composing) {
      _composingInput = composingInput;
      _composingSpan = TextSpan(
        style: baseStyle,
        children: _underlineComposingRange(
          span.children!.cast<TextSpan>(),
          composing.start,
          composing.end,
        ),
      );
    }
    return _composingSpan!;
  }

  void _degradeSyntaxSpan(
    String newText,
    String lang,
    Brightness brightness,
    TextStyle baseStyle,
  ) {
    _cachedText = newText;
    _cachedLanguage = lang;
    _cachedBrightness = brightness;
    _cachedBaseStyle = baseStyle;
    _cachedLines = const [];
    _cachedLineSpans = const [];
    _cachedDegraded = true;
    _syntaxSpan = TextSpan(
      style: baseStyle,
      children: [TextSpan(text: newText, style: baseStyle)],
    );
  }

  int _countNewlines(String s, int start, int end) {
    var count = 0;
    for (var i = start; i < end; i++) {
      if (s.codeUnitAt(i) == 0x0A) count++;
    }
    return count;
  }

  void _rebuildSyntaxSpan(
    String newText,
    String lang,
    Brightness brightness,
    TextStyle baseStyle,
  ) {
    if (newText.length > kMaxHighlightedDocumentChars) {
      _degradeSyntaxSpan(newText, lang, brightness, baseStyle);
      return;
    }

    final oldText = _cachedText;
    final canIncrement =
        oldText != null &&
        !_cachedDegraded &&
        _cachedLanguage == lang &&
        _cachedBrightness == brightness &&
        _cachedBaseStyle == baseStyle;

    if (!canIncrement) {
      final newLines = newText.split('\n');
      if (newLines.length > kMaxHighlightedDocumentLines) {
        _degradeSyntaxSpan(newText, lang, brightness, baseStyle);
        return;
      }
      _cachedLines = newLines;
      _cachedLineSpans = List<List<TextSpan>>.generate(
        newLines.length,
        (i) => highlightCodeLine(
          newLines[i],
          brightness: brightness,
          baseStyle: baseStyle,
          language: lang,
        ),
        growable: true,
      );
      _cachedDegraded = false;
    } else {
      final oldLen = oldText.length;
      final newLen = newText.length;
      var prefix = 0;
      final minLen = math.min(oldLen, newLen);
      while (prefix < minLen &&
          oldText.codeUnitAt(prefix) == newText.codeUnitAt(prefix)) {
        prefix++;
      }
      var oldSuffixEnd = oldLen;
      var newSuffixEnd = newLen;
      while (oldSuffixEnd > prefix &&
          newSuffixEnd > prefix &&
          oldText.codeUnitAt(oldSuffixEnd - 1) ==
              newText.codeUnitAt(newSuffixEnd - 1)) {
        oldSuffixEnd--;
        newSuffixEnd--;
      }

      final oldStartLine = _countNewlines(oldText, 0, prefix);
      final oldEndLine =
          oldStartLine + _countNewlines(oldText, prefix, oldSuffixEnd);
      final lineStartOffset =
          prefix == 0 ? 0 : oldText.lastIndexOf('\n', prefix - 1) + 1;
      final nlAfter = newText.indexOf('\n', newSuffixEnd);
      final newLineEndOffset = nlAfter == -1 ? newLen : nlAfter;
      final replacementLines =
          newText.substring(lineStartOffset, newLineEndOffset).split('\n');

      final oldCount = oldEndLine - oldStartLine + 1;
      final newCount = replacementLines.length;
      final resultingLineCount = _cachedLines.length - oldCount + newCount;
      if (resultingLineCount > kMaxHighlightedDocumentLines) {
        _degradeSyntaxSpan(newText, lang, brightness, baseStyle);
        return;
      }

      // Reuse unchanged boundary lines so pure line inserts/deletes skip re-tokenizing them.
      var reuseStart = 0;
      while (reuseStart < oldCount &&
          reuseStart < newCount &&
          _cachedLines[oldStartLine + reuseStart] ==
              replacementLines[reuseStart]) {
        reuseStart++;
      }
      var reuseEnd = 0;
      while (reuseEnd < oldCount - reuseStart &&
          reuseEnd < newCount - reuseStart &&
          _cachedLines[oldEndLine - reuseEnd] ==
              replacementLines[newCount - 1 - reuseEnd]) {
        reuseEnd++;
      }

      final replacementSpans = List<List<TextSpan>>.generate(
        newCount,
        (i) {
          if (i < reuseStart) {
            return _cachedLineSpans[oldStartLine + i];
          }
          if (i >= newCount - reuseEnd) {
            return _cachedLineSpans[oldEndLine - (newCount - 1 - i)];
          }
          return highlightCodeLine(
            replacementLines[i],
            brightness: brightness,
            baseStyle: baseStyle,
            language: lang,
          );
        },
        growable: false,
      );

      _cachedLines.replaceRange(oldStartLine, oldEndLine + 1, replacementLines);
      _cachedLineSpans.replaceRange(
        oldStartLine,
        oldEndLine + 1,
        replacementSpans,
      );
    }

    _cachedText = newText;
    _cachedLanguage = lang;
    _cachedBrightness = brightness;
    _cachedBaseStyle = baseStyle;

    final newlineSpan = TextSpan(text: '\n', style: baseStyle);
    final children = <TextSpan>[];
    for (var i = 0; i < _cachedLineSpans.length; i++) {
      if (i > 0) children.add(newlineSpan);
      children.addAll(_cachedLineSpans[i]);
    }
    _syntaxSpan = TextSpan(style: baseStyle, children: children);
  }

  List<TextSpan> _underlineComposingRange(
    List<TextSpan> spans,
    int start,
    int end,
  ) {
    if (start >= end) return spans;
    final out = <TextSpan>[];
    var cursor = 0;
    for (final sp in spans) {
      final t = sp.text ?? '';
      final spStart = cursor;
      final spEnd = cursor + t.length;
      cursor = spEnd;
      if (t.isEmpty || spEnd <= start || spStart >= end) {
        out.add(sp);
        continue;
      }
      final hiStart = math.max(start, spStart) - spStart;
      final hiEnd = math.min(end, spEnd) - spStart;
      if (hiStart > 0) {
        out.add(TextSpan(text: t.substring(0, hiStart), style: sp.style));
      }
      out.add(TextSpan(
        text: t.substring(hiStart, hiEnd),
        style: (sp.style ?? const TextStyle()).copyWith(
          decoration: TextDecoration.underline,
        ),
      ));
      if (hiEnd < t.length) {
        out.add(TextSpan(text: t.substring(hiEnd), style: sp.style));
      }
    }
    return out;
  }

  List<TextSpan> _highlightSearchMatches(
    List<TextSpan> spans,
    List<Match> ranges,
    Color matchBg,
  ) {
    if (ranges.isEmpty) return spans;
    final out = <TextSpan>[];
    var cursor = 0;
    var rangeIndex = 0;
    for (final sp in spans) {
      final t = sp.text ?? '';
      final spStart = cursor;
      final spEnd = cursor + t.length;
      cursor = spEnd;
      if (t.isEmpty) {
        out.add(sp);
        continue;
      }
      var localPos = 0;
      while (rangeIndex < ranges.length && ranges[rangeIndex].end <= spStart) {
        rangeIndex++;
      }
      for (var i = rangeIndex; i < ranges.length; i++) {
        final r = ranges[i];
        if (r.start >= spEnd) break;
        final hiStart = math.max(r.start, spStart) - spStart;
        final hiEnd = math.min(r.end, spEnd) - spStart;
        if (hiStart > localPos) {
          out.add(TextSpan(text: t.substring(localPos, hiStart), style: sp.style));
        }
        out.add(TextSpan(
          text: t.substring(hiStart, hiEnd),
          style: (sp.style ?? const TextStyle()).copyWith(backgroundColor: matchBg),
        ));
        localPos = hiEnd;
      }
      if (localPos < t.length) {
        out.add(TextSpan(text: t.substring(localPos), style: sp.style));
      }
    }
    return out;
  }
}

final RegExp _editorWordCharRe = RegExp(r'[\p{L}\p{N}_]', unicode: true);
final RegExp _editorWordEndCharRe = RegExp(r'[\p{L}\p{N}\p{M}_]', unicode: true);

RegExp buildEditorSearchRegex(
  String query, {
  bool caseSensitive = false,
  bool wholeWord = false,
}) {
  final escaped = RegExp.escape(query);
  if (!wholeWord || query.isEmpty) {
    return RegExp(escaped, caseSensitive: caseSensitive, unicode: true);
  }
  final runes = query.runes;
  final startsWithWord = _editorWordCharRe.hasMatch(
    String.fromCharCode(runes.first),
  );
  final endsWithWord = _editorWordEndCharRe.hasMatch(
    String.fromCharCode(runes.last),
  );
  final prefix = startsWithWord ? r'(?<![\p{L}\p{N}\p{M}_])' : '';
  final suffix = endsWithWord ? r'(?![\p{L}\p{N}\p{M}_])' : '';
  return RegExp(
    '$prefix$escaped$suffix',
    caseSensitive: caseSensitive,
    unicode: true,
  );
}

class _EditorSearchPattern implements Pattern {
  _EditorSearchPattern(
    this.text,
    String query, {
    bool caseSensitive = false,
    bool wholeWord = false,
  }) : _regex = buildEditorSearchRegex(
         query,
         caseSensitive: caseSensitive,
         wholeWord: wholeWord,
       );

  final String text;
  final RegExp _regex;
  late final List<Match> matches = _regex.allMatches(text).toList();

  @override
  Iterable<Match> allMatches(String string, [int start = 0]) =>
      start == 0 && string == text ? matches : _regex.allMatches(string, start);

  @override
  Match? matchAsPrefix(String string, [int start = 0]) =>
      _regex.matchAsPrefix(string, start);
}

// =============================================================================
// 2. Fast Workspace Full-Text Grep & Symbol Lookup (Go to Definition / Refs)
// =============================================================================

class WorkspaceGrepHit {
  const WorkspaceGrepHit({
    required this.filePath,
    required this.relativePath,
    required this.lineNumber,
    required this.lineText,
    this.isDefinition = false,
  });

  final String filePath;
  final String relativePath;
  final int lineNumber;
  final String lineText;
  final bool isDefinition;
}

const Set<String> _kIgnoredDirs = {
  '.git',
  '.dart_tool',
  'build',
  'target',
  'node_modules',
  '.idea',
  '.vscode',
  '__pycache__',
  '.gradle',
  'dist',
  'out',
};

const Set<String> _kSearchableExts = {
  '.dart', '.rs', '.ts', '.tsx', '.js', '.jsx', '.py', '.go', '.kt', '.kts',
  '.java', '.c', '.cc', '.cpp', '.h', '.hpp', '.cs', '.json', '.yaml', '.yml',
  '.toml', '.md', '.txt', '.xml', '.html', '.css', '.scss', '.sh', '.ps1',
  '.sql', '.proto', '.cmake', '.gradle',
};

const Duration _kGitGrepTimeout = Duration(seconds: 30);
const Duration _kFallbackGrepTimeout = Duration(seconds: 15);
const int _kGitGrepStderrLimit = 4096;
const int _kBinarySniffBytes = 8192;

RegExp _buildDefinitionRegex(String query) {
  final escapedQ = RegExp.escape(query);
  return RegExp(
    '^\\s*(?:pub(?:\\([^)]*\\))?\\s+)?(?:export\\s+)?(?:abstract\\s+)?(?:sealed\\s+)?(?:async\\s+)?'
    '(?:class|enum|mixin|extension|struct|trait|impl|fn|func|def|interface|type|const|typedef|void|Future(?:<[^>]*>)?|Stream(?:<[^>]*>)?|Widget|String|int|double|bool)\\s+'
    '$escapedQ\\b',
    caseSensitive: false,
  );
}

void _sortGrepHits(
  List<WorkspaceGrepHit> hits, {
  required bool definitionsOnly,
}) {
  if (!definitionsOnly || hits.length <= 1) return;
  hits.sort((a, b) {
    final defCmp = (b.isDefinition ? 1 : 0) - (a.isDefinition ? 1 : 0);
    if (defCmp != 0) return defCmp;
    final pathCmp = a.relativePath.compareTo(b.relativePath);
    if (pathCmp != 0) return pathCmp;
    return a.lineNumber.compareTo(b.lineNumber);
  });
}

/// Parses a single NUL-delimited `git grep -n -z` output record.
/// Expects a path relative to [rootPath] (as emitted by `git grep`); if an
/// absolute path is passed anyway, [rootPath] is not prepended.
@visibleForTesting
WorkspaceGrepHit? parseGitGrepLine(
  String rawLine,
  String rootPath, {
  RegExp? defRe,
  bool? windows,
}) {
  final firstNul = rawLine.indexOf('\x00');
  if (firstNul <= 0) return null;
  final secondNul = rawLine.indexOf('\x00', firstNul + 1);
  if (secondNul <= firstNul + 1) return null;

  final rawRel = rawLine.substring(0, firstNul);
  final lineNo = int.tryParse(rawLine.substring(firstNul + 1, secondNul));
  if (lineNo == null || lineNo <= 0) return null;

  // Git separates path components with `/`; on POSIX a backslash is a
  // legal filename character, not another directory separator.
  final useWindows = windows ?? Platform.isWindows;
  final pathContext = useWindows ? p.windows : p.posix;
  final rel = useWindows ? rawRel.replaceAll('\\', '/') : rawRel;
  if (rel.isEmpty) return null;
  final filePath = pathContext.isAbsolute(rel)
      ? rel
      : pathContext.joinAll([rootPath, ...rel.split('/')]);
  final lineText = rawLine.substring(secondNul + 1).trim();
  final isDef = defRe?.hasMatch(lineText) ?? false;
  return WorkspaceGrepHit(
    filePath: filePath,
    relativePath: rel,
    lineNumber: lineNo,
    lineText: lineText,
    isDefinition: isDef,
  );
}

Future<({bool handled, List<WorkspaceGrepHit> hits})> _grepWithGit(
  String rootPath,
  String query, {
  required bool definitionsOnly,
  required int maxHits,
  required RegExp defRe,
  bool Function()? isCurrent,
}) async {
  Process process;
  try {
    process = await startGitProcess([
      '--no-pager',
      '-c',
      'core.quotepath=false',
      '-c',
      'grep.fallbackToNoIndex=false',
      'grep',
      '--no-color',
      '--no-column',
      '--no-textconv',
      '--no-heading',
      '--no-break',
      '--exclude-standard',
      '-H',
      '-n',
      '-I',
      '-i',
      '-F',
      '-z',
      '--untracked',
      '-e',
      query,
      '--',
    ], workingDirectory: rootPath);
  } on ProcessException catch (e) {
    reportCaughtError('WORKSPACE_GREP', e, null, 'DEBUG');
    return (handled: false, hits: const <WorkspaceGrepHit>[]);
  } on FileSystemException catch (e) {
    reportCaughtError('WORKSPACE_GREP', e, null, 'DEBUG');
    return (handled: false, hits: const <WorkspaceGrepHit>[]);
  }

  const decoder = Utf8Decoder(allowMalformed: true);
  final stdoutRaw = process.stdout;
  var stdoutStarted = false;
  final stdoutLines = StreamIterator(
    stdoutRaw.transform(decoder).transform(const LineSplitter()),
  );
  final stderrBuf = StringBuffer();
  var stderrBytes = 0;
  final stderrSub = process.stderr
      .transform(decoder)
      .listen(
        (chunk) {
          if (stderrBytes < _kGitGrepStderrLimit) {
            final remaining = _kGitGrepStderrLimit - stderrBytes;
            final chunkBytes = utf8.encode(chunk);
            if (chunkBytes.length <= remaining) {
              stderrBuf.write(chunk);
              stderrBytes += chunkBytes.length;
            } else {
              var added = 0;
              for (final rune in chunk.runes) {
                final size = rune <= 0x7F
                    ? 1
                    : rune <= 0x7FF
                    ? 2
                    : rune <= 0xFFFF
                    ? 3
                    : 4;
                if (added + size > remaining) break;
                stderrBuf.writeCharCode(rune);
                added += size;
              }
              stderrBytes = _kGitGrepStderrLimit;
            }
          }
        },
        onError: (Object e) {
          reportCaughtError('WORKSPACE_GREP', e, null, 'DEBUG');
        },
      );
  final stderrDone = stderrSub.asFuture<void>();

  var timedOut = false;
  var stoppedEarly = false;
  var processStopped = false;
  var completedNormally = false;
  final hits = <WorkspaceGrepHit>[];

  void cancelPipe() {
    if (stdoutStarted) {
      stdoutLines.cancel().ignore();
    } else {
      stdoutRaw.listen(null).cancel().ignore();
    }
  }

  void stopProcess() {
    if (processStopped) return;
    processStopped = true;
    process.kill(ProcessSignal.sigkill);
    cancelPipe();
    stderrSub.cancel().ignore();
    process.exitCode.ignore();
    stderrDone.ignore();
  }

  final timer = Timer(_kGitGrepTimeout, () {
    timedOut = true;
    stopProcess();
  });

  try {
    if (isCurrent?.call() == false) {
      stoppedEarly = true;
      stopProcess();
      return (handled: true, hits: const <WorkspaceGrepHit>[]);
    }
    stdoutStarted = true;
    while (await stdoutLines.moveNext()) {
      if (isCurrent?.call() == false) {
        stoppedEarly = true;
        stopProcess();
        return (handled: true, hits: const <WorkspaceGrepHit>[]);
      }
      final hit = parseGitGrepLine(
        stdoutLines.current,
        rootPath,
        defRe: defRe,
      );
      if (hit == null) continue;
      if (definitionsOnly && !hit.isDefinition) continue;
      hits.add(hit);
      if (hits.length >= maxHits) {
        stoppedEarly = true;
        stopProcess();
        break;
      }
    }
    completedNormally = true;
  } finally {
    timer.cancel();
    if (!completedNormally || stoppedEarly || timedOut) {
      stopProcess();
    } else {
      await stdoutLines.cancel();
    }
  }

  if (timedOut) {
    reportCaughtError('WORKSPACE_GREP', 'git grep timed out', null, 'WARN');
    return (handled: true, hits: hits);
  }
  if (stoppedEarly) {
    return (handled: true, hits: hits);
  }

  final exitCode = await process.exitCode;
  await stderrDone;
  if (exitCode == 0 || exitCode == 1) {
    return (handled: true, hits: hits);
  }
  if (stderrBuf.isNotEmpty) {
    reportCaughtError(
      'WORKSPACE_GREP',
      'git grep exit $exitCode: ${stderrBuf.toString().trim()}',
      null,
      'DEBUG',
    );
  }
  return (handled: false, hits: const <WorkspaceGrepHit>[]);
}

Future<({List<WorkspaceGrepHit> hits, List<String> errors, bool timedOut})>
_grepWorkspaceInIsolate(
  String rootPath,
  String query,
  bool definitionsOnly,
  int maxHits,
) async {
  final rootDir = Directory(rootPath);
  final lowerQ = query.toLowerCase();
  final defRe = _buildDefinitionRegex(query);
  final hits = <WorkspaceGrepHit>[];
  final errors = <String>[];
  final stopwatch = Stopwatch()..start();
  var timedOut = false;

  bool isExpired() {
    if (timedOut) return true;
    if (stopwatch.elapsed >= _kFallbackGrepTimeout) {
      timedOut = true;
      return true;
    }
    return false;
  }

  Future<void> walk(Directory dir, int depth) async {
    if (depth > 8 || hits.length >= maxHits || isExpired()) return;
    final entities = <FileSystemEntity>[];
    try {
      await for (final entity in dir.list(followLinks: false)) {
        if (isExpired()) return;
        entities.add(entity);
      }
    } catch (e) {
      if (errors.length < 16) errors.add('$e');
      return;
    }
    for (final entity in entities) {
      if (hits.length >= maxHits || isExpired()) return;
      final name = p.basename(entity.path);
      if (entity is Directory) {
        if (_kIgnoredDirs.contains(name) || name.startsWith('.')) continue;
        await walk(entity, depth + 1);
      } else if (entity is File) {
        final ext = p.extension(name).toLowerCase();
        if (!_kSearchableExts.contains(ext)) continue;
        try {
          final stat = await entity.stat();
          if (stat.size > 512 * 1024) continue;
          final bytes = await entity.readAsBytes();
          final sniffLen = math.min(bytes.length, _kBinarySniffBytes);
          var isBinary = false;
          for (var i = 0; i < sniffLen; i++) {
            if (bytes[i] == 0) {
              isBinary = true;
              break;
            }
          }
          if (isBinary) continue;
          final content = const Utf8Decoder(allowMalformed: true).convert(bytes);
          if (!content.toLowerCase().contains(lowerQ)) continue;
          final lines = content.split('\n');
          final relativePath = p.relative(entity.path, from: rootPath);
          final rel = Platform.isWindows
              ? relativePath.replaceAll('\\', '/')
              : relativePath;
          for (var i = 0; i < lines.length; i++) {
            final line = lines[i];
            if (!line.toLowerCase().contains(lowerQ)) continue;
            final isDef = defRe.hasMatch(line);
            if (definitionsOnly && !isDef) continue;
            hits.add(WorkspaceGrepHit(
              filePath: entity.path,
              relativePath: rel,
              lineNumber: i + 1,
              lineText: line.trim(),
              isDefinition: isDef,
            ));
            if (hits.length >= maxHits) break;
          }
        } catch (e) {
          if (errors.length < 16) errors.add('$e');
        }
      }
    }
  }

  await walk(rootDir, 0);
  _sortGrepHits(hits, definitionsOnly: definitionsOnly);
  return (hits: hits, errors: errors, timedOut: timedOut);
}

/// Scans [rootPath] for lines matching [query] (case-insensitive substring).
/// Uses `git grep -n -I --untracked` inside Git repositories (respecting
/// `.gitignore`) and falls back to [Isolate.run] outside Git repositories.
/// When [definitionsOnly] is true, returns stably sorted symbol declarations.
Future<List<WorkspaceGrepHit>> grepWorkspaceFiles(
  String rootPath,
  String query, {
  bool definitionsOnly = false,
  int maxHits = 120,
  bool Function()? isCurrent,
}) async {
  final q = query.trim();
  if (rootPath.isEmpty || q.isEmpty || maxHits <= 0) return const [];
  // Single-line grep cannot match newlines or NUL; git grep treats \n in -e
  // as pattern alternation and Process.start rejects \x00 with ArgumentError.
  if (q.contains('\n') || q.contains('\r') || q.contains('\x00')) {
    return const [];
  }
  if (isCurrent?.call() == false) return const [];
  final rootDir = Directory(rootPath);
  if (!await rootDir.exists()) return const [];
  if (isCurrent?.call() == false) return const [];

  final defRe = _buildDefinitionRegex(q);
  final gitRes = await _grepWithGit(
    rootPath,
    q,
    definitionsOnly: definitionsOnly,
    maxHits: maxHits,
    defRe: defRe,
    isCurrent: isCurrent,
  );
  if (gitRes.handled) {
    if (isCurrent?.call() == false) return const [];
    final hits = List<WorkspaceGrepHit>.from(gitRes.hits);
    _sortGrepHits(hits, definitionsOnly: definitionsOnly);
    return hits;
  }

  if (isCurrent?.call() == false) return const [];
  // Note: Isolate.run cannot poll `isCurrent` mid-walk without switching to
  // Isolate.spawn + kill(). The worker enforces _kFallbackGrepTimeout, and
  // stale results are discarded below if `isCurrent` flipped before return.
  final fallback = await Isolate.run(
    () => _grepWorkspaceInIsolate(rootPath, q, definitionsOnly, maxHits),
  );
  if (fallback.timedOut) {
    reportCaughtError(
      'WORKSPACE_GREP',
      'fallback grep timed out after ${_kFallbackGrepTimeout.inSeconds}s',
      null,
      'WARN',
    );
  }
  for (final err in fallback.errors) {
    reportCaughtError('WORKSPACE_GREP', err, null, 'DEBUG');
  }
  if (isCurrent?.call() == false) return const [];
  return fallback.hits;
}

// =============================================================================
// 3. Per-Hunk Reverse Patch Engine (Granular Accept / Reject per Hunk)
// =============================================================================

class DiffHunk {
  const DiffHunk({
    required this.hunkIndex,
    required this.rawStartIdx,
    required this.rawEndIdx,
    required this.addedCount,
    required this.removedCount,
  });

  final int hunkIndex;
  final int rawStartIdx;
  final int rawEndIdx;
  final int addedCount;
  final int removedCount;
}

/// Groups contiguous added/removed rows in [diff] into discrete hunks.
List<DiffHunk> extractDiffHunks(ComputedDiff diff) {
  final rows = diff.rawRows;
  final out = <DiffHunk>[];
  var i = 0;
  var hunkIdx = 0;
  while (i < rows.length) {
    if (rows[i].kind == DiffRowKind.context) {
      i++;
      continue;
    }
    final start = i;
    var add = 0;
    var rem = 0;
    while (i < rows.length && rows[i].kind != DiffRowKind.context) {
      if (!rows[i].isNoNewlineMarker) {
        if (rows[i].kind == DiffRowKind.added) add++;
        if (rows[i].kind == DiffRowKind.removed) rem++;
      }
      i++;
    }
    out.add(DiffHunk(
      hunkIndex: hunkIdx++,
      rawStartIdx: start,
      rawEndIdx: i,
      addedCount: add,
      removedCount: rem,
    ));
  }
  return out;
}

String revertComputedHunk(ComputedDiff diff, DiffHunk target) {
  final outLines = <String>[];
  for (var i = 0; i < diff.rawRows.length; i++) {
    final row = diff.rawRows[i];
    if (row.isNoNewlineMarker) continue;
    final inTarget = i >= target.rawStartIdx && i < target.rawEndIdx;
    if (row.kind == DiffRowKind.context) {
      outLines.add(row.text);
    } else if (inTarget) {
      // Revert this hunk: keep removed (original) lines, drop added lines.
      if (row.kind == DiffRowKind.removed) {
        outLines.add(row.text);
      }
    } else {
      // Keep other hunks' edits: keep added lines, drop removed lines.
      if (row.kind == DiffRowKind.added) {
        outLines.add(row.text);
      }
    }
  }
  if (outLines.isEmpty) return '';
  final touchesEnd = target.rawEndIdx == diff.rawRows.length;
  final trailingNewline = touchesEnd
      ? diff.originalEndsWithNewline
      : diff.modifiedEndsWithNewline;
  return trailingNewline ? '${outLines.join('\n')}\n' : outLines.join('\n');
}

// =============================================================================
// 4. Visual Image Diff Card (Side-by-Side & Before/After Slider)
// =============================================================================

class VisualImageDiffCard extends StatefulWidget {
  const VisualImageDiffCard({
    super.key,
    required this.filePath,
    required this.fileName,
    required this.displayDir,
    this.beforeBytes,
    this.afterBytes,
    this.onOpenFile,
    this.onRevertFile,
    this.onCollapse,
    this.beforeUnavailable = false,
    this.afterLabel = 'After',
  });

  final String filePath;
  final String fileName;
  final String displayDir;
  final Uint8List? beforeBytes;
  final Uint8List? afterBytes;
  final VoidCallback? onOpenFile;
  final VoidCallback? onRevertFile;
  final VoidCallback? onCollapse;
  final bool beforeUnavailable;
  final String afterLabel;

  @override
  State<VisualImageDiffCard> createState() => _VisualImageDiffCardState();
}

class _VisualImageDiffCardState extends State<VisualImageDiffCard> {
  bool _sliderMode = false;
  double _sliderPos = 0.5;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final hasBoth = widget.beforeBytes != null && widget.afterBytes != null;

    return Material(
      color: scheme.surface,
      borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            color: scheme.surfaceContainer,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            child: Row(
              children: [
                if (widget.onCollapse != null)
                  IconButton(
                    tooltip: context.tr('Collapse image diff'),
                    visualDensity: VisualDensity.compact,
                    iconSize: 16,
                    onPressed: widget.onCollapse,
                    icon: const Icon(Symbols.keyboard_arrow_down_rounded),
                  ),
                Icon(Symbols.image_rounded, size: 15, color: scheme.primary),
                const SizedBox(width: 7),
                Expanded(
                  child: Text(
                    widget.fileName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w600),
                  ),
                ),
                if (hasBoth) ...[
                  SegmentedButton<bool>(
                    segments: [
                      ButtonSegment(value: false, label: Text(context.tr('Side-by-Side'))),
                      ButtonSegment(value: true, label: Text(context.tr('Slider'))),
                    ],
                    selected: {_sliderMode},
                    showSelectedIcon: false,
                    style: SegmentedButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      textStyle: textTheme.labelSmall,
                    ),
                    onSelectionChanged: (s) => setState(() => _sliderMode = s.first),
                  ),
                  const SizedBox(width: 6),
                ],
                if (widget.onRevertFile != null)
                  IconButton(
                    tooltip: context.tr('Revert image'),
                    visualDensity: VisualDensity.compact,
                    iconSize: 15,
                    onPressed: widget.onRevertFile,
                    icon: const Icon(Symbols.undo_rounded),
                  ),
                if (widget.onOpenFile != null)
                  IconButton(
                    tooltip: context.tr('Open image'),
                    visualDensity: VisualDensity.compact,
                    iconSize: 15,
                    onPressed: widget.onOpenFile,
                    icon: const Icon(Symbols.open_in_new_rounded),
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(12),
            child: hasBoth && _sliderMode
                ? _buildSliderCompare(scheme)
                : _buildSideBySide(scheme, textTheme),
          ),
        ],
      ),
    );
  }

  Widget _buildSideBySide(ColorScheme scheme, TextTheme textTheme) {
    Widget pane(String label, Uint8List? bytes, Color tagColor, String emptyText) {
      return Expanded(
        child: Container(
          decoration: BoxDecoration(
            color: scheme.surfaceContainerLowest,
            borderRadius: BorderRadius.circular(10),
          ),
          padding: const EdgeInsets.all(8),
          child: Column(
            children: [
              Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  label,
                  style: textTheme.labelSmall?.copyWith(
                    color: tagColor,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(height: 6),
              SizedBox(
                height: 220,
                child: bytes != null
                    ? Image.memory(
                        bytes,
                        fit: BoxFit.contain,
                        cacheWidth: boundedImageCachePxForDpr(
                          640,
                          MediaQuery.devicePixelRatioOf(context),
                        ),
                      )
                    : Center(
                        child: Text(
                          emptyText,
                          style: textTheme.labelSmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
              ),
            ],
          ),
        ),
      );
    }

    return Row(
      children: [
        pane(
          context.tr('Before'),
          widget.beforeBytes,
          scheme.error,
          widget.beforeUnavailable ? context.tr('Snapshot unavailable') : context.tr('Not present'),
        ),
        const SizedBox(width: 10),
        pane(
          context.tr(widget.afterLabel),
          widget.afterBytes,
          scheme.onSurface,
          context.tr('Not present'),
        ),
      ],
    );
  }

  Widget _buildSliderCompare(ColorScheme scheme) {
    return Column(
      children: [
        SizedBox(
          height: 260,
          child: LayoutBuilder(
            builder: (context, constraints) {
              final w = constraints.maxWidth;
              final splitX = w * _sliderPos;
              final cacheWidth = boundedImageCachePxForDpr(
                w,
                MediaQuery.devicePixelRatioOf(context),
              );
              return GestureDetector(
                onHorizontalDragUpdate: (d) {
                  setState(() {
                    _sliderPos = (_sliderPos + d.delta.dx / w).clamp(0.0, 1.0);
                  });
                },
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    Image.memory(
                      widget.afterBytes!,
                      fit: BoxFit.contain,
                      cacheWidth: cacheWidth,
                    ),
                    ClipRect(
                      clipper: _LeftClipper(splitX),
                      child: Image.memory(
                        widget.beforeBytes!,
                        fit: BoxFit.contain,
                        cacheWidth: cacheWidth,
                      ),
                    ),
                    Positioned(
                      left: splitX - 1,
                      top: 0,
                      bottom: 0,
                      child: Container(width: 2, color: scheme.primary),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
        Slider(
          value: _sliderPos,
          onChanged: (v) => setState(() => _sliderPos = v),
        ),
      ],
    );
  }
}

class _LeftClipper extends CustomClipper<Rect> {
  const _LeftClipper(this.width);
  final double width;

  @override
  Rect getClip(Size size) => Rect.fromLTWH(0, 0, width, size.height);

  @override
  bool shouldReclip(covariant _LeftClipper oldClipper) => oldClipper.width != width;
}
