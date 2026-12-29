import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart'
    show GestureBinding, PointerScrollEvent;
import 'package:flutter/services.dart';
import '../../l10n/strings.dart';
import '../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../theme.dart' show kCodeFontFamily;

const _richCacheEntries = 64;
const _richCacheSourceLimit = 8192;
const _mermaidLineLimit = 4096;
final _latexAstCache = <String, LatexNode>{};
final _mermaidGraphCache = <String, MermaidGraph>{};
final _mermaidLayoutCache =
    <(MermaidGraph, double, double, TextDirection), _MermaidLayout>{};

void clearRichRendererCaches() {
  _latexAstCache.clear();
  _mermaidGraphCache.clear();
  _mermaidLayoutCache.clear();
}

V _cached<K, V extends Object>(Map<K, V> cache, K key, V Function() build) {
  final hit = cache.remove(key);
  if (hit != null) {
    cache[key] = hit;
    return hit;
  }
  final value = build();
  if (cache.length >= _richCacheEntries) cache.remove(cache.keys.first);
  cache[key] = value;
  return value;
}

// =============================================================================
// 1. Native Graphical LaTeX Math Renderer (Widget-tree AST, zero WebView)
// =============================================================================

const Map<String, String> _kLatexSymbols = {
  'alpha': 'α',
  'beta': 'β',
  'gamma': 'γ',
  'delta': 'δ',
  'epsilon': 'ε',
  'varepsilon': 'ε',
  'zeta': 'ζ',
  'eta': 'η',
  'theta': 'θ',
  'vartheta': 'ϑ',
  'iota': 'ι',
  'kappa': 'κ',
  'lambda': 'λ',
  'mu': 'μ',
  'nu': 'ν',
  'xi': 'ξ',
  'pi': 'π',
  'rho': 'ρ',
  'sigma': 'σ',
  'tau': 'τ',
  'upsilon': 'υ',
  'phi': 'φ',
  'varphi': 'ϕ',
  'chi': 'χ',
  'psi': 'ψ',
  'omega': 'ω',
  'Gamma': 'Γ',
  'Delta': 'Δ',
  'Theta': 'Θ',
  'Lambda': 'Λ',
  'Xi': 'Ξ',
  'Pi': 'Π',
  'Sigma': 'Σ',
  'Phi': 'Φ',
  'Psi': 'Ψ',
  'Omega': 'Ω',
  'infty': '∞',
  'partial': '∂',
  'nabla': '∇',
  'pm': '±',
  'mp': '∓',
  'times': '×',
  'cdot': '·',
  'div': '÷',
  'leq': '≤',
  'le': '≤',
  'geq': '≥',
  'ge': '≥',
  'neq': '≠',
  'ne': '≠',
  'approx': '≈',
  'equiv': '≡',
  'sim': '∼',
  'propto': '∝',
  'in': '∈',
  'notin': '∉',
  'subset': '⊂',
  'subseteq': '⊆',
  'supset': '⊃',
  'supseteq': '⊇',
  'cup': '∪',
  'cap': '∩',
  'emptyset': '∅',
  'forall': '∀',
  'exists': '∃',
  'neg': '¬',
  'land': '∧',
  'lor': '∨',
  'rightarrow': '→',
  'to': '→',
  'leftarrow': '←',
  'leftrightarrow': '↔',
  'Rightarrow': '⇒',
  'Leftarrow': '⇐',
  'Leftrightarrow': '⇔',
  'mapsto': '↦',
  'dots': '…',
  'ldots': '…',
  'cdots': '⋯',
  'mathbb{R}': 'ℝ',
  'mathbb{N}': 'ℕ',
  'mathbb{Z}': 'ℤ',
  'mathbb{C}': 'ℂ',
  'mathbb{Q}': 'ℚ',
};

const Map<String, String> _kBigOperators = {
  'sum': '∑',
  'prod': '∏',
  'int': '∫',
  'iint': '∬',
  'oint': '∮',
  'bigcup': '⋃',
  'bigcap': '⋂',
  'lim': 'lim',
};

sealed class LatexNode {
  const LatexNode();
}

class LatexSeq extends LatexNode {
  const LatexSeq(this.children);
  final List<LatexNode> children;
}

class LatexText extends LatexNode {
  const LatexText(this.text, {this.italic = false, this.bold = false});
  final String text;
  final bool italic;
  final bool bold;
}

class LatexFrac extends LatexNode {
  const LatexFrac(this.numerator, this.denominator);
  final LatexNode numerator;
  final LatexNode denominator;
}

class LatexSqrt extends LatexNode {
  const LatexSqrt(this.radicand, {this.index});
  final LatexNode radicand;
  final LatexNode? index;
}

class LatexScript extends LatexNode {
  const LatexScript(this.base, {this.sup, this.sub});
  final LatexNode base;
  final LatexNode? sup;
  final LatexNode? sub;
}

class LatexBigOp extends LatexNode {
  const LatexBigOp(this.symbol, {this.lower, this.upper});
  final String symbol;
  final LatexNode? lower;
  final LatexNode? upper;
}

class LatexAccent extends LatexNode {
  const LatexAccent(this.accent, this.base, {this.below = false});
  final String accent;
  final LatexNode base;
  final bool below;
}

class LatexMatrix extends LatexNode {
  const LatexMatrix(this.rows, {this.leftDelim = '(', this.rightDelim = ')'});
  final List<List<LatexNode>> rows;
  final String leftDelim;
  final String rightDelim;
}

const int _latexMaxLength = 64 * 1024;
const int _latexMaxDepth = 256;
const int _latexMaxNodes = 2048;

const Map<String, String> _kLatexAccents = {
  'hat': 'ˆ',
  'widehat': 'ˆ',
  'tilde': '˜',
  'widetilde': '˜',
  'bar': '¯',
  'overline': '¯',
  'vec': '→',
  'dot': '˙',
  'ddot': '¨',
  'acute': '´',
  'grave': '`',
  'check': 'ˇ',
  'breve': '˘',
  'underline': '_',
};

class _LatexLimitExceeded implements Exception {
  const _LatexLimitExceeded();
}

/// Parses a LaTeX math expression into a renderable [LatexNode] tree.
LatexNode parseLatexExpression(String input) {
  final source = input.trim();
  if (source.length > _latexMaxLength) {
    return LatexText(source);
  }
  LatexNode parse() {
    try {
      return _LatexParser(source).parseSequence();
    } on _LatexLimitExceeded {
      return LatexText(source);
    }
  }

  return source.length <= _richCacheSourceLimit
      ? _cached(_latexAstCache, source, parse)
      : parse();
}

class _LatexParser {
  _LatexParser(this.src, {int initialDepth = 0, int initialNodes = 0})
    : _depth = initialDepth,
      _nodes = initialNodes;
  final String src;
  int pos = 0;
  int _depth;
  int _nodes;

  static bool _isAsciiLetter(int cu) =>
      (cu >= 0x41 && cu <= 0x5A) || (cu >= 0x61 && cu <= 0x7A);
  static bool _isDigitOrDot(int cu) =>
      (cu >= 0x30 && cu <= 0x39) || cu == 0x2E;

  void _countNode() {
    if (++_nodes > _latexMaxNodes) throw const _LatexLimitExceeded();
  }

  bool get eof => pos >= src.length;
  String get peek => eof ? '' : src[pos];

  void skipSpaces() {
    while (!eof && (src[pos] == ' ' || src[pos] == '\t' || src[pos] == '\n' || src[pos] == '\r')) {
      pos++;
    }
  }

  LatexNode parseSequence({String? stopChar, String? stopCmd}) {
    if (++_depth > _latexMaxDepth) throw const _LatexLimitExceeded();
    try {
      final nodes = <LatexNode>[];
      while (!eof) {
        skipSpaces();
        if (eof) break;
        if (stopChar != null && peek == stopChar) {
          pos++;
          break;
        }
        if (peek == '}' && stopChar != '}') {
          pos++;
          _countNode();
          nodes.add(const LatexText('}'));
          continue;
        }
        if (stopCmd != null && src.startsWith(stopCmd, pos)) {
          break;
        }
        final atom = _parseAtom();
        if (atom == null) break;

        // Attach optional superscript/subscript (^ and _).
        LatexNode? sup;
        LatexNode? sub;
        while (!eof) {
          skipSpaces();
          if (eof) break;
          if (peek == '^' && sup == null) {
            pos++;
            sup = _parseGroupOrSingle();
          } else if (peek == '_' && sub == null) {
            pos++;
            sub = _parseGroupOrSingle();
          } else {
            break;
          }
        }

        if (atom is LatexBigOp && (sup != null || sub != null)) {
          nodes.add(LatexBigOp(atom.symbol, lower: sub, upper: sup));
        } else if (sup != null || sub != null) {
          nodes.add(LatexScript(atom, sup: sup, sub: sub));
        } else {
          nodes.add(atom);
        }
      }
      if (nodes.length == 1) return nodes.first;
      return LatexSeq(List.unmodifiable(nodes));
    } finally {
      _depth--;
    }
  }

  LatexNode _parseGroupOrSingle() {
    skipSpaces();
    if (eof) return const LatexText('');
    if (peek == '{') {
      pos++;
      return parseSequence(stopChar: '}');
    }
    if (++_depth > _latexMaxDepth) throw const _LatexLimitExceeded();
    try {
      return _parseAtom(singleToken: true) ?? const LatexText('');
    } finally {
      _depth--;
    }
  }

  String _readCommandName() {
    final start = pos;
    while (!eof && _isAsciiLetter(src.codeUnitAt(pos))) {
      pos++;
    }
    if (pos == start && !eof) {
      pos++;
    }
    return src.substring(start, pos);
  }

  LatexNode? _parseAtom({bool singleToken = false}) {
    skipSpaces();
    if (eof) return null;
    _countNode();
    final ch = peek;

    if (ch == '{') {
      pos++;
      return parseSequence(stopChar: '}');
    }

    if (ch == '}') {
      return null;
    }

    if (ch == r'\') {
      pos++;
      if (eof) return const LatexText(r'\');
      final cmd = _readCommandName();

      if (cmd == 'displaystyle' ||
          cmd == 'textstyle' ||
          cmd == 'scriptstyle' ||
          cmd == 'scriptscriptstyle' ||
          cmd == 'limits' ||
          cmd == 'nolimits' ||
          cmd == 'relax') {
        return const LatexText('');
      }

      if (cmd == 'frac' || cmd == 'dfrac' || cmd == 'tfrac') {
        final num = _parseGroupOrSingle();
        final den = _parseGroupOrSingle();
        return LatexFrac(num, den);
      }

      if (cmd == 'sqrt') {
        skipSpaces();
        LatexNode? idx;
        if (!eof && peek == '[') {
          pos++;
          idx = parseSequence(stopChar: ']');
        }
        final rad = _parseGroupOrSingle();
        return LatexSqrt(rad, index: idx);
      }

      if (cmd == 'begin') {
        skipSpaces();
        final env = _readBraceText();
        return _parseEnvironment(env);
      }

      if (cmd == 'left' || cmd == 'right') {
        skipSpaces();
        if (!eof) {
          final d = src[pos++];
          if (d == '.') return const LatexText('');
          if (d == r'\' && !eof) {
            final sym = _readCommandName();
            if (sym == '{' || sym == '}') return LatexText(sym);
            return LatexText(_kLatexSymbols[sym] ?? sym);
          }
          return LatexText(d);
        }
        return const LatexText('');
      }

      if (_kLatexAccents.containsKey(cmd)) {
        final base = _parseGroupOrSingle();
        return LatexAccent(
          _kLatexAccents[cmd]!,
          base,
          below: cmd == 'underline',
        );
      }

      if (cmd == 'text' ||
          cmd == 'mathrm' ||
          cmd == 'operatorname' ||
          cmd == 'mathsf' ||
          cmd == 'mathtt') {
        final inner = _readBraceText();
        return LatexText(inner);
      }

      if (cmd == 'mathcal' ||
          cmd == 'mathscr' ||
          cmd == 'mathfrak' ||
          cmd == 'mathit' ||
          cmd == 'textit' ||
          cmd == 'emph') {
        final inner = _readBraceText();
        return LatexText(inner, italic: true);
      }

      if (cmd == 'mathbf' || cmd == 'boldsymbol' || cmd == 'textbf') {
        final inner = _readBraceText();
        return LatexText(inner, bold: true);
      }

      if (cmd == 'mathbb') {
        final inner = _readBraceText();
        return LatexText(_kLatexSymbols['mathbb{$inner}'] ?? inner, bold: true);
      }

      if (cmd == ',' || cmd == ';' || cmd == ':' || cmd == 'quad' || cmd == 'qquad') {
        return LatexText(cmd == 'quad' || cmd == 'qquad' ? '  ' : ' ');
      }

      if (_kBigOperators.containsKey(cmd)) {
        return LatexBigOp(_kBigOperators[cmd]!);
      }

      if (_kLatexSymbols.containsKey(cmd)) {
        return LatexText(_kLatexSymbols[cmd]!);
      }

      if (cmd == '{' || cmd == '}' || cmd == '%' || cmd == '_') {
        return LatexText(cmd);
      }

      return LatexText(cmd);
    }

    // Numbers or identifiers or operators
    final cu = ch.codeUnitAt(0);
    if (_isAsciiLetter(cu)) {
      pos++;
      return LatexText(ch, italic: true);
    }
    if (_isDigitOrDot(cu)) {
      if (singleToken) {
        pos++;
        return LatexText(ch);
      }
      final start = pos;
      while (!eof && _isDigitOrDot(src.codeUnitAt(pos))) {
        pos++;
      }
      return LatexText(src.substring(start, pos));
    }

    pos++;
    if (ch == '+' || ch == '-' || ch == '=' || ch == '<' || ch == '>') {
      return LatexText(' $ch ');
    }
    return LatexText(ch);
  }

  String _readBraceText() {
    skipSpaces();
    if (eof) return '';
    if (peek != '{') return src[pos++];
    pos++;
    var depth = 1;
    final start = pos;
    while (!eof && depth > 0) {
      if (src[pos] == r'\' && pos + 1 < src.length) {
        pos += 2;
        continue;
      }
      if (src[pos] == '{') depth++;
      if (src[pos] == '}') depth--;
      pos++;
    }
    final end = depth == 0 ? pos - 1 : pos;
    return src.substring(start, end);
  }

  LatexNode _parseEnvironment(String env) {
    if (++_depth > _latexMaxDepth) throw const _LatexLimitExceeded();
    try {
      final beginTag = '\\begin{$env}';
      final endTag = '\\end{$env}';
      var depth = 1;
      var search = pos;
      var endIdx = -1;
      while (depth > 0) {
        final nextBegin = src.indexOf(beginTag, search);
        final nextEnd = src.indexOf(endTag, search);
        if (nextEnd < 0) break;
        if (nextBegin >= 0 && nextBegin < nextEnd) {
          if (!_isEscapedBackslash(src, nextBegin)) {
            depth++;
          }
          search = nextBegin + beginTag.length;
        } else {
          if (!_isEscapedBackslash(src, nextEnd)) {
            depth--;
            if (depth == 0) {
              endIdx = nextEnd;
            }
          }
          search = nextEnd + endTag.length;
        }
      }
      final body =
          endIdx >= 0 ? src.substring(pos, endIdx) : src.substring(pos);
      pos = endIdx >= 0 ? endIdx + endTag.length : src.length;

      final rawRows = _splitEnvTopLevel(body, r'\\')
          .map((r) => r.trim())
          .where((r) => r.isNotEmpty)
          .toList();
      final rows = <List<LatexNode>>[];
      for (final r in rawRows) {
        _countNode();
        final row = <LatexNode>[];
        for (final cell in _splitEnvTopLevel(r, '&')) {
          _countNode();
          final sub = _LatexParser(
            cell.trim(),
            initialDepth: _depth,
            initialNodes: _nodes,
          );
          row.add(sub.parseSequence());
          _nodes = sub._nodes;
        }
        rows.add(row);
      }

      final (left, right) = switch (env) {
        'bmatrix' => ('[', ']'),
        'Bmatrix' => ('{', '}'),
        'vmatrix' => ('|', '|'),
        'Vmatrix' => ('‖', '‖'),
        'matrix' || 'aligned' || 'align' || 'cases' => ('', ''),
        _ => ('(', ')'),
      };
      return LatexMatrix(
        List.unmodifiable(rows.map((row) => List<LatexNode>.unmodifiable(row))),
        leftDelim: left,
        rightDelim: right,
      );
    } finally {
      _depth--;
    }
  }
}

bool _isEscapedBackslash(String src, int index) {
  var count = 0;
  for (var i = index - 1; i >= 0 && src.codeUnitAt(i) == 0x5c; i--) {
    count++;
  }
  return count.isOdd;
}

List<String> _splitEnvTopLevel(String input, String delimiter) {
  final parts = <String>[];
  var start = 0;
  var envDepth = 0;
  var i = 0;
  while (i < input.length) {
    if (envDepth > 0 && input.startsWith(r'\\', i)) {
      i += 2;
      continue;
    }
    if (input.startsWith(r'\begin{', i) && !_isEscapedBackslash(input, i)) {
      envDepth++;
      i += 7;
      continue;
    }
    if (input.startsWith(r'\end{', i) &&
        envDepth > 0 &&
        !_isEscapedBackslash(input, i)) {
      envDepth--;
      i += 5;
      continue;
    }
    if (envDepth == 0 && input.startsWith(delimiter, i)) {
      parts.add(input.substring(start, i));
      i += delimiter.length;
      start = i;
      continue;
    }
    i++;
  }
  parts.add(input.substring(start));
  return parts;
}

/// Renders an inline LaTeX math expression natively inside text spans.
class InlineLatexMathView extends StatelessWidget {
  const InlineLatexMathView({
    super.key,
    required this.source,
    this.fontSize = 14,
  });

  final String source;
  final double fontSize;

  @override
  Widget build(BuildContext context) {
    final ast = parseLatexExpression(source);
    return Semantics(
      label: source,
      excludeSemantics: true,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2),
        child: _LatexNodeView(ast, fontSize),
      ),
    );
  }
}

/// Renders a LaTeX display math block natively using Flutter widgets.
class NativeLatexMathView extends StatefulWidget {
  const NativeLatexMathView({
    super.key,
    required this.source,
    this.fontSize = 15,
  });

  final String source;
  final double fontSize;

  @override
  State<NativeLatexMathView> createState() => _NativeLatexMathViewState();
}

class _NativeLatexMathViewState extends State<NativeLatexMathView> {
  bool _showSource = false;
  bool _copied = false;
  Timer? _copyReset;
  late LatexNode _ast;

  @override
  void initState() {
    super.initState();
    _ast = parseLatexExpression(widget.source);
  }

  @override
  void didUpdateWidget(covariant NativeLatexMathView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.source != widget.source) {
      _ast = parseLatexExpression(widget.source);
    }
  }

  Future<void> _copySource() async {
    await Clipboard.setData(ClipboardData(text: widget.source));
    if (!mounted) return;
    setState(() => _copied = true);
    _copyReset?.cancel();
    _copyReset = Timer(const Duration(milliseconds: 1600), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  void dispose() {
    _copyReset?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final ast = _ast;

    return Material(
      color: scheme.surfaceContainerLow,
      borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 6, 8, 0),
            child: Row(
              children: [
                Text(
                  context.tr('Math'),
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                ),
                const Spacer(),
                InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: () => setState(() => _showSource = !_showSource),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    child: Text(
                      _showSource ? context.tr('Rendered') : 'LaTeX',
                      style: Theme.of(context).textTheme.labelSmall?.copyWith(
                            color: scheme.primary,
                          ),
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                IconButton(
                  tooltip: _copied ? context.tr('Copied') : context.tr('Copy LaTeX'),
                  onPressed: _copySource,
                  iconSize: 13,
                  constraints: const BoxConstraints(),
                  style: IconButton.styleFrom(
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    padding: const EdgeInsets.all(4),
                  ),
                  color: _copied ? scheme.primary : scheme.onSurfaceVariant,
                  icon: Icon(
                    _copied ? Symbols.check_rounded : Symbols.content_copy_rounded,
                  ),
                ),
              ],
            ),
          ),
          if (_showSource)
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.fromLTRB(14, 6, 14, 12),
              child: SelectableText(
                widget.source,
                style: TextStyle(
                  fontFamily: kCodeFontFamily,
                  fontSize: widget.fontSize - 2,
                  color: scheme.onSurface,
                ),
              ),
            )
          else
            Semantics(
              label: widget.source,
              excludeSemantics: true,
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
                child: _LatexNodeView(ast, widget.fontSize),
              ),
            ),
        ],
      ),
    );
  }

}

// =============================================================================
// 2. Native Graphical Mermaid Canvas Renderer (CustomPainter, zero WebView)
// =============================================================================

enum MermaidDiagramKind { flowchart, sequence, state }

enum MermaidNodeShape { rect, rounded, diamond, circle, startEnd }

class MermaidNode {
  const MermaidNode({
    required this.id,
    required this.label,
    this.shape = MermaidNodeShape.rounded,
  });

  final String id;
  final String label;
  final MermaidNodeShape shape;
}

class MermaidEdge {
  const MermaidEdge({
    required this.from,
    required this.to,
    this.label = '',
    this.dashed = false,
    this.thick = false,
  });

  final String from;
  final String to;
  final String label;
  final bool dashed;
  final bool thick;
}

class MermaidGraph {
  const MermaidGraph({
    required this.kind,
    required this.horizontal,
    required this.nodes,
    required this.edges,
  }) : _cacheLayout = false;

  MermaidGraph._parsed(
    this._cacheLayout, {
    required this.kind,
    required this.horizontal,
    required Iterable<MermaidNode> nodes,
    required Iterable<MermaidEdge> edges,
  }) : nodes = List.unmodifiable(nodes),
       edges = List.unmodifiable(edges);

  final MermaidDiagramKind kind;
  final bool horizontal;
  final List<MermaidNode> nodes;
  final List<MermaidEdge> edges;
  final bool _cacheLayout;

  bool get isRenderable => nodes.isNotEmpty && edges.isNotEmpty;
}

/// Parses Mermaid flowchart/graph, sequenceDiagram, or stateDiagram source
/// into a [MermaidGraph] suitable for Canvas layout and painting.
MermaidGraph parseMermaidDiagram(String source) {
  if (source.length > _richCacheSourceLimit) {
    return _parseMermaidDiagram(source);
  }
  return _cached(
    _mermaidGraphCache,
    source,
    () => _parseMermaidDiagram(source),
  );
}

@visibleForTesting
MermaidGraph parseMermaidForTest(String source) => parseMermaidDiagram(source);

const _mermaidMaxNodes = 128;
const _mermaidMaxEdges = 256;
const _mermaidMaxSourceLength = 64 * 1024;
const _mermaidMaxLines = 2048;

MermaidGraph _emptyMermaidGraph(MermaidDiagramKind kind, bool horizontal) =>
    MermaidGraph._parsed(
      false,
      kind: kind,
      horizontal: horizontal,
      nodes: const [],
      edges: const [],
    );

MermaidGraph _parseMermaidDiagram(String source) {
  if (source.length > _mermaidMaxSourceLength) {
    return _emptyMermaidGraph(MermaidDiagramKind.flowchart, false);
  }
  final lines = <String>[];
  var start = 0;
  while (start <= source.length && lines.length <= _mermaidMaxLines) {
    final nl = source.indexOf('\n', start);
    var end = nl == -1 ? source.length : nl;
    if (end > start && source.codeUnitAt(end - 1) == 0x0D) {
      end--;
    }
    if (end - start <= _mermaidLineLimit) {
      lines.add(source.substring(start, end));
    }
    if (nl == -1) break;
    start = nl + 1;
  }
  if (lines.length > _mermaidMaxLines) {
    return _emptyMermaidGraph(MermaidDiagramKind.flowchart, false);
  }
  var kind = MermaidDiagramKind.flowchart;
  var horizontal = false;

  for (final raw in lines) {
    final l = raw.trim();
    if (l.isEmpty || l.startsWith('%%')) continue;
    if (l.startsWith('sequenceDiagram')) {
      kind = MermaidDiagramKind.sequence;
      break;
    }
    if (l.startsWith('stateDiagram')) {
      kind = MermaidDiagramKind.state;
      break;
    }
    if (l.startsWith('graph ') || l.startsWith('flowchart ')) {
      kind = MermaidDiagramKind.flowchart;
      final upper = l.toUpperCase();
      horizontal = upper.contains(' LR') || upper.contains(' RL');
      break;
    }
  }

  final nodeMap = <String, MermaidNode>{};
  final edges = <MermaidEdge>[];
  var limitExceeded = false;
  MermaidGraph graph({required bool horizontal}) => limitExceeded
      ? _emptyMermaidGraph(kind, horizontal)
      : MermaidGraph._parsed(
          source.length <= _richCacheSourceLimit,
          kind: kind,
          horizontal: horizontal,
          nodes: nodeMap.values,
          edges: edges,
        );

  void ensureNode(String id, [String? label, MermaidNodeShape? shape]) {
    if (limitExceeded) return;
    final cleanId = id.trim();
    if (cleanId.isEmpty) return;
    final cleanLabel =
        (label ?? '').trim().replaceAll('"', '').replaceAll("'", '');
    final existing = nodeMap[cleanId];
    if (existing == null) {
      if (nodeMap.length >= _mermaidMaxNodes) {
        limitExceeded = true;
        return;
      }
      nodeMap[cleanId] = MermaidNode(
        id: cleanId,
        label: cleanLabel.isNotEmpty ? cleanLabel : cleanId,
        shape: shape ??
            (cleanId == '[*]'
                ? MermaidNodeShape.startEnd
                : MermaidNodeShape.rounded),
      );
    } else if (cleanLabel.isNotEmpty && existing.label == existing.id) {
      nodeMap[cleanId] = MermaidNode(
        id: cleanId,
        label: cleanLabel,
        shape: shape ?? existing.shape,
      );
    }
  }

  void addEdge(MermaidEdge edge) {
    if (limitExceeded) return;
    if (edges.length >= _mermaidMaxEdges) {
      limitExceeded = true;
      return;
    }
    edges.add(edge);
  }

  if (kind == MermaidDiagramKind.sequence) {
    final partRe = RegExp(r'^(?:participant|actor)\s+([A-Za-z0-9_]+)(?:\s+as\s+(.+))?$');
    final msgRe = RegExp(r'^([A-Za-z0-9_]+)\s*(--?>>?|--?>|->)\s*([A-Za-z0-9_]+)\s*:\s*(.*)$');
    for (final raw in lines) {
      if (limitExceeded) break;
      final line = raw.trim();
      if (line.isEmpty || line.startsWith('%%') || line.startsWith('sequenceDiagram')) {
        continue;
      }
      final pm = partRe.firstMatch(line);
      if (pm != null) {
        ensureNode(pm.group(1)!, pm.group(2), MermaidNodeShape.rect);
        continue;
      }
      final mm = msgRe.firstMatch(line);
      if (mm != null) {
        final from = mm.group(1)!;
        final arrow = mm.group(2)!;
        final to = mm.group(3)!;
        final label = (mm.group(4) ?? '').trim();
        ensureNode(from, null, MermaidNodeShape.rect);
        ensureNode(to, null, MermaidNodeShape.rect);
        addEdge(MermaidEdge(
          from: from,
          to: to,
          label: label,
          dashed: arrow.startsWith('--'),
        ));
      }
    }
    return graph(horizontal: true);
  }

  if (kind == MermaidDiagramKind.state) {
    final stateRe = RegExp(r'^(\[\*\]|[A-Za-z0-9_]+)\s*-->\s*(\[\*\]|[A-Za-z0-9_]+)(?:\s*:\s*(.*))?$');
    for (final raw in lines) {
      if (limitExceeded) break;
      final line = raw.trim();
      if (line.isEmpty || line.startsWith('%%') || line.startsWith('stateDiagram')) {
        continue;
      }
      final sm = stateRe.firstMatch(line);
      if (sm != null) {
        final from = sm.group(1)!;
        final to = sm.group(2)!;
        final label = (sm.group(3) ?? '').trim();
        ensureNode(from, from == '[*]' ? 'Start' : from);
        ensureNode(to, to == '[*]' ? 'End' : to);
        addEdge(MermaidEdge(from: from, to: to, label: label));
      }
    }
    return graph(horizontal: false);
  }

  // Flowchart / Graph parser
  const nodePattern =
      r'([A-Za-z0-9_]+)(?:\s*(\(\(|\(\[|\[|\(|\{)([^\]\)\}]+)(?:\)\)|\]\)|\]|\)|\}))?';
  const edgePattern =
      r'\s*(--+>|==+>|-\.+->)\s*(?:\|([^|]+)\|\s*)?' + nodePattern;
  final nodeRe = RegExp(nodePattern);
  final edgeRe = RegExp(edgePattern);

  MermaidNodeShape shapeFromOpen(String? open) => switch (open) {
        '{' => MermaidNodeShape.diamond,
        '((' => MermaidNodeShape.circle,
        '[' => MermaidNodeShape.rect,
        _ => MermaidNodeShape.rounded,
      };

  for (final raw in lines) {
    if (limitExceeded) break;
    final line = raw.trim();
    if (line.isEmpty ||
        line.startsWith('%%') ||
        line.startsWith('graph ') ||
        line.startsWith('flowchart ') ||
        line.startsWith('subgraph ') ||
        line == 'end' ||
        line.startsWith('style ') ||
        line.startsWith('classDef ')) {
      continue;
    }
    for (final statement in _mermaidFlowStatements(line)) {
      if (limitExceeded) break;
      final firstNode = nodeRe.matchAsPrefix(statement);
      if (firstNode == null) continue;
      var segment = edgeRe.matchAsPrefix(statement, firstNode.end);
      if (segment == null) continue;
      var from = firstNode.group(1)!;
      ensureNode(from, firstNode.group(3), shapeFromOpen(firstNode.group(2)));
      while (segment != null && !limitExceeded) {
        final arrow = segment.group(1)!;
        final to = segment.group(3)!;
        ensureNode(to, segment.group(5), shapeFromOpen(segment.group(4)));
        addEdge(
          MermaidEdge(
            from: from,
            to: to,
            label: (segment.group(2) ?? '').trim(),
            dashed: arrow.contains('.'),
            thick: arrow.contains('='),
          ),
        );
        from = to;
        segment = edgeRe.matchAsPrefix(statement, segment.end);
      }
    }
  }

  return graph(horizontal: horizontal);
}

Iterable<String> _mermaidFlowStatements(String line) sync* {
  if (!line.contains(';')) {
    yield line;
    return;
  }

  var start = 0;
  int? labelEnd;
  for (var i = 0; i < line.length; i++) {
    final unit = line.codeUnitAt(i);
    if (labelEnd != null) {
      if (unit == labelEnd) labelEnd = null;
    } else if (unit == 0x3b) { // ;
      yield line.substring(start, i).trim();
      start = i + 1;
    } else {
      // Node shapes and |edge labels| can contain statement separators.
      labelEnd = switch (unit) {
        0x28 => 0x29, // ( )
        0x5b => 0x5d, // [ ]
        0x7b => 0x7d, // { }
        0x7c => 0x7c, // | |
        _ => null,
      };
    }
  }
  yield line.substring(start).trim();
}

class NativeMermaidCanvas extends StatefulWidget {
  const NativeMermaidCanvas({
    super.key,
    required this.graph,
    this.source,
  });

  final MermaidGraph graph;
  final String? source;

  @override
  State<NativeMermaidCanvas> createState() => _NativeMermaidCanvasState();
}

class _NativeMermaidCanvasState extends State<NativeMermaidCanvas> {
  static const double _minScale = 0.6;
  static const double _maxScale = 2.2;

  final TransformationController _transformationController =
      TransformationController();

  @override
  void dispose() {
    _transformationController.dispose();
    super.dispose();
  }

  bool _isCtrlPressed() {
    final keys = HardwareKeyboard.instance.logicalKeysPressed;
    return keys.contains(LogicalKeyboardKey.controlLeft) ||
        keys.contains(LogicalKeyboardKey.controlRight);
  }

  Matrix4 _clampTransform(Matrix4 matrix, double scale, Size canvasSize) {
    final viewport = context.size;
    if (viewport == null || viewport.isEmpty) return matrix;
    const margin = 24.0;
    final scaledW = canvasSize.width * scale;
    final scaledH = canvasSize.height * scale;
    final minTx = math.min(0.0, viewport.width - scaledW) - margin;
    final maxTx = math.max(0.0, viewport.width - scaledW) + margin;
    final minTy = math.min(0.0, viewport.height - scaledH) - margin;
    final maxTy = math.max(0.0, viewport.height - scaledH) + margin;
    final t = matrix.getTranslation();
    final tx = t.x.clamp(minTx, maxTx);
    final ty = t.y.clamp(minTy, maxTy);
    if (tx != t.x || ty != t.y) {
      matrix.setTranslationRaw(tx, ty, t.z);
    }
    return matrix;
  }

  void _zoomAt(Offset focalPoint, double scrollDeltaDy, Size canvasSize) {
    final currentScale = _transformationController.value.getMaxScaleOnAxis();
    final scaleFactor = math.exp(-scrollDeltaDy / 200.0);
    final nextScale = (currentScale * scaleFactor).clamp(_minScale, _maxScale);
    if ((nextScale - currentScale).abs() < 1e-6) return;
    final ratio = nextScale / currentScale;
    final current = _transformationController.value.clone();
    final next = Matrix4.identity()
      ..translateByDouble(focalPoint.dx, focalPoint.dy, 0, 1)
      ..scaleByDouble(ratio, ratio, 1, 1)
      ..translateByDouble(-focalPoint.dx, -focalPoint.dy, 0, 1)
      ..multiply(current);
    _transformationController.value = _clampTransform(
      next,
      nextScale,
      canvasSize,
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textScaler = MediaQuery.textScalerOf(context);
    final textDirection = Directionality.of(context);
    final graph = widget.graph;
    _MermaidLayout computeLayout() =>
        _computeLayout(graph, textScaler, textDirection);
    // The canvas measures intrinsic geometry before the viewport constrains it.
    final layout = graph._cacheLayout
        ? _cached(_mermaidLayoutCache, (
            graph,
            textScaler.scale(_mermaidNodeStyle.fontSize!),
            textScaler.scale(_mermaidEdgeStyle.fontSize!),
            textDirection,
          ), computeLayout)
        : computeLayout();

    return ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: 420),
      child: Listener(
        onPointerSignal: (event) {
          if (event is PointerScrollEvent &&
              event.scrollDelta.dy != 0 &&
              _isCtrlPressed()) {
            GestureBinding.instance.pointerSignalResolver.register(event, (_) {
              _zoomAt(
                event.localPosition,
                event.scrollDelta.dy,
                layout.canvasSize,
              );
            });
          }
        },
        child: InteractiveViewer(
          transformationController: _transformationController,
          scaleEnabled: false,
          constrained: false,
          boundaryMargin: const EdgeInsets.all(24),
          minScale: _minScale,
          maxScale: _maxScale,
          child: Semantics(
            container: true,
            image: true,
            excludeSemantics: true,
            label: (widget.source?.trim().isNotEmpty ?? false)
                ? widget.source!.trim()
                : graph.nodes.map((n) => n.label).join(', '),
            child: CustomPaint(
              size: layout.canvasSize,
              painter: _MermaidPainter(
                graph: graph,
                layout: layout,
                scheme: scheme,
                textScaler: textScaler,
                textDirection: textDirection,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _MermaidLayout {
  const _MermaidLayout({
    required this.canvasSize,
    required this.nodeRects,
    this.sequenceRowHeight = 0,
    this.sequenceLabelOffset = 0,
  });

  final Size canvasSize;
  final Map<String, Rect> nodeRects;
  final double sequenceRowHeight;
  final double sequenceLabelOffset;
}

const _mermaidNodeStyle = TextStyle(fontSize: 12, fontWeight: FontWeight.w600);
const _mermaidEdgeStyle = TextStyle(
  fontSize: 10.5,
  fontWeight: FontWeight.w500,
);

double _nodeLabelWidth(double width, MermaidNodeShape shape) => switch (shape) {
  MermaidNodeShape.diamond => width / 2 - 8,
  MermaidNodeShape.circle => width * 0.7 - 8,
  _ => width - 14,
};

TextPainter _mermaidLabel(
  String label,
  TextStyle style,
  TextScaler textScaler,
  TextDirection textDirection, {
  required int maxLines,
  required double maxWidth,
}) => TextPainter(
  text: TextSpan(text: label, style: style),
  textAlign: TextAlign.center,
  maxLines: maxLines,
  ellipsis: '…',
  textScaler: textScaler,
  textDirection: textDirection,
)..layout(maxWidth: maxWidth);

_MermaidLayout _computeLayout(
  MermaidGraph graph,
  TextScaler textScaler,
  TextDirection textDirection,
) {
  final nodeScale = textScaler.scale(12) / 12;
  final edgeScale = textScaler.scale(10.5) / 10.5;
  final pad = 24 * math.max(1.0, edgeScale);
  final boxW =
      (graph.kind == MermaidDiagramKind.sequence ? 112.0 : 148.0) *
      math.max(1.0, nodeScale);
  var labelHeight = 0.0;
  for (final node in graph.nodes) {
    if (node.shape == MermaidNodeShape.startEnd) continue;
    final painter = _mermaidLabel(
      node.label,
      _mermaidNodeStyle,
      textScaler,
      textDirection,
      maxLines: 2,
      maxWidth: _nodeLabelWidth(boxW, node.shape),
    );
    labelHeight = math.max(labelHeight, painter.height);
    painter.dispose();
  }
  var edgeLabelHeight = 0.0;
  var edgeLabelWidth = 0.0;
  for (final edge in graph.edges) {
    if (edge.label.isEmpty) continue;
    final painter = _mermaidLabel(
      edge.label,
      _mermaidEdgeStyle,
      textScaler,
      textDirection,
      maxLines: 1,
      maxWidth: 140 * math.max(1.0, edgeScale),
    );
    edgeLabelHeight = math.max(edgeLabelHeight, painter.height + 4);
    edgeLabelWidth = math.max(edgeLabelWidth, painter.width + 10);
    painter.dispose();
  }
  if (graph.kind == MermaidDiagramKind.sequence) {
    final colW = math.max(boxW + 36, edgeLabelWidth + 16);
    final boxH = math.max(34 * nodeScale, labelHeight + 10);
    final labelOffset = math.max(12.0, edgeLabelHeight / 2 + 4);
    final rowH = math.max(44.0, labelOffset + edgeLabelHeight / 2 + 12);
    final rects = <String, Rect>{};
    for (var i = 0; i < graph.nodes.length; i++) {
      final cx = pad + i * colW + colW / 2;
      rects[graph.nodes[i].id] = Rect.fromCenter(
        center: Offset(cx, pad + boxH / 2),
        width: boxW,
        height: boxH,
      );
    }
    final width = math.max(260.0, pad * 2 + graph.nodes.length * colW);
    final height = math.max(
      140.0,
      pad * 2 + boxH + graph.edges.length * rowH + labelOffset + 12,
    );
    return _MermaidLayout(
      canvasSize: Size(width, height),
      nodeRects: rects,
      sequenceRowHeight: rowH,
      sequenceLabelOffset: labelOffset,
    );
  }

  // BFS topological layering for flowchart / stateDiagram.
  final inDegree = <String, int>{for (final n in graph.nodes) n.id: 0};
  final adj = <String, List<String>>{for (final n in graph.nodes) n.id: []};
  for (final e in graph.edges) {
    adj[e.from]?.add(e.to);
    inDegree[e.to] = (inDegree[e.to] ?? 0) + 1;
  }

  final layer = <String, int>{};
  final queue = <String>[
    for (final n in graph.nodes)
      if ((inDegree[n.id] ?? 0) == 0) n.id,
  ];
  if (queue.isEmpty && graph.nodes.isNotEmpty) {
    queue.add(graph.nodes.first.id);
  }
  for (final id in queue) {
    layer[id] = 0;
  }
  var head = 0;
  while (head < queue.length) {
    final cur = queue[head++];
    final curL = layer[cur] ?? 0;
    for (final next in adj[cur] ?? const <String>[]) {
      final candidate = curL + 1;
      if (!layer.containsKey(next)) {
        layer[next] = candidate;
        queue.add(next);
      } else if (candidate > layer[next]! && candidate < graph.nodes.length) {
        layer[next] = candidate;
      }
    }
  }
  for (final n in graph.nodes) {
    layer.putIfAbsent(n.id, () => 0);
  }

  final byLayer = <int, List<MermaidNode>>{};
  for (final n in graph.nodes) {
    byLayer.putIfAbsent(layer[n.id] ?? 0, () => []).add(n);
  }
  final sortedLayers = byLayer.keys.toList()..sort();

  final nodeW = boxW;
  final regularHeight = math.max(44 * nodeScale, labelHeight + 14);
  double heightFor(MermaidNode node) => switch (node.shape) {
    MermaidNodeShape.startEnd => 28,
    MermaidNodeShape.diamond => math.max(regularHeight, labelHeight * 2 + 10),
    MermaidNodeShape.circle => nodeW,
    _ => regularHeight,
  };
  final nodeH = graph.nodes.fold(
    regularHeight,
    (h, n) => math.max(h, heightFor(n)),
  );
  final gapMain = math.max(
    56.0,
    (graph.horizontal ? edgeLabelWidth : edgeLabelHeight) + 16,
  );
  const gapCross = 28.0;

  final rects = <String, Rect>{};
  var maxW = 0.0;
  var maxH = 0.0;

  if (graph.horizontal) {
    for (var li = 0; li < sortedLayers.length; li++) {
      final group = byLayer[sortedLayers[li]]!;
      final x = pad + li * (nodeW + gapMain);
      for (var gi = 0; gi < group.length; gi++) {
        final n = group[gi];
        final w = n.shape == MermaidNodeShape.startEnd ? 28.0 : nodeW;
        final h = heightFor(n);
        final y = pad + gi * (nodeH + gapCross) + (nodeH - h) / 2;
        rects[n.id] = Rect.fromLTWH(x, y, w, h);
        maxW = math.max(maxW, x + w + pad);
        maxH = math.max(maxH, y + h + pad);
      }
    }
  } else {
    for (var li = 0; li < sortedLayers.length; li++) {
      final group = byLayer[sortedLayers[li]]!;
      final y = pad + li * (nodeH + gapMain);
      for (var gi = 0; gi < group.length; gi++) {
        final n = group[gi];
        final w = n.shape == MermaidNodeShape.startEnd ? 28.0 : nodeW;
        final h = heightFor(n);
        final x = pad + gi * (nodeW + gapCross) + (nodeW - w) / 2;
        final centeredY = y + (nodeH - h) / 2;
        rects[n.id] = Rect.fromLTWH(x, centeredY, w, h);
        maxW = math.max(maxW, x + w + pad);
        maxH = math.max(maxH, centeredY + h + pad);
      }
    }
  }

  return _MermaidLayout(
    canvasSize: Size(math.max(240.0, maxW), math.max(120.0, maxH)),
    nodeRects: rects,
  );
}

class _MermaidPainter extends CustomPainter {
  const _MermaidPainter({
    required this.graph,
    required this.layout,
    required this.scheme,
    required this.textScaler,
    required this.textDirection,
  });

  final MermaidGraph graph;
  final _MermaidLayout layout;
  final ColorScheme scheme;
  final TextScaler textScaler;
  final TextDirection textDirection;

  @override
  void paint(Canvas canvas, Size size) {
    if (graph.kind == MermaidDiagramKind.sequence) {
      _paintSequence(canvas, size);
      return;
    }

    // 1. Paint edges first (under nodes)
    for (final edge in graph.edges) {
      final fromRect = layout.nodeRects[edge.from];
      final toRect = layout.nodeRects[edge.to];
      if (fromRect == null || toRect == null) continue;
      _paintFlowEdge(canvas, fromRect, toRect, edge);
    }

    // 2. Paint nodes
    for (final node in graph.nodes) {
      final rect = layout.nodeRects[node.id];
      if (rect == null) continue;
      _paintNode(canvas, rect, node);
    }
  }

  void _paintSequence(Canvas canvas, Size size) {
    final lifelinePaint = Paint()
      ..color = scheme.outlineVariant.withValues(alpha: 0.6)
      ..strokeWidth = 1.2;
    final bottomY = size.height - 16;

    for (final node in graph.nodes) {
      final rect = layout.nodeRects[node.id]!;
      _drawDashedLine(
        canvas,
        Offset(rect.center.dx, rect.bottom),
        Offset(rect.center.dx, bottomY),
        lifelinePaint,
      );
      _paintNode(canvas, rect, node);
    }

    final rowH = layout.sequenceRowHeight;
    final labelOffset = layout.sequenceLabelOffset;
    final startY =
        (layout.nodeRects.values.firstOrNull?.bottom ?? 56) + labelOffset + 16;
    final linePaint = Paint()
      ..color = scheme.primary
      ..strokeWidth = 1.5
      ..style = PaintingStyle.stroke;

    for (var i = 0; i < graph.edges.length; i++) {
      final e = graph.edges[i];
      final fromRect = layout.nodeRects[e.from];
      final toRect = layout.nodeRects[e.to];
      if (fromRect == null || toRect == null) continue;
      final y = startY + i * rowH;
      final p1 = Offset(fromRect.center.dx, y);
      final p2 = Offset(toRect.center.dx, y);
      if (e.dashed) {
        _drawDashedLine(canvas, p1, p2, linePaint);
      } else {
        canvas.drawLine(p1, p2, linePaint);
      }
      _drawArrowHead(canvas, p1, p2, scheme.primary);
      if (e.label.isNotEmpty) {
        _drawLabelPill(
          canvas,
          Offset((p1.dx + p2.dx) / 2, y - labelOffset),
          e.label,
        );
      }
    }
  }

  void _paintFlowEdge(Canvas canvas, Rect from, Rect to, MermaidEdge edge) {
    final paint = Paint()
      ..color = scheme.outline.withValues(alpha: 0.85)
      ..strokeWidth = edge.thick ? 2.4 : 1.5
      ..style = PaintingStyle.stroke;

    final Offset start;
    final Offset end;
    if (graph.horizontal) {
      if (to.center.dx >= from.center.dx) {
        start = Offset(from.right, from.center.dy);
        end = Offset(to.left, to.center.dy);
      } else {
        start = Offset(from.left, from.center.dy);
        end = Offset(to.right, to.center.dy);
      }
    } else {
      if (to.center.dy >= from.center.dy) {
        start = Offset(from.center.dx, from.bottom);
        end = Offset(to.center.dx, to.top);
      } else {
        start = Offset(from.center.dx, from.top);
        end = Offset(to.center.dx, to.bottom);
      }
    }

    final path = Path()..moveTo(start.dx, start.dy);
    final midX = (start.dx + end.dx) / 2;
    final midY = (start.dy + end.dy) / 2;
    if (graph.horizontal) {
      path.cubicTo(midX, start.dy, midX, end.dy, end.dx, end.dy);
    } else {
      path.cubicTo(start.dx, midY, end.dx, midY, end.dx, end.dy);
    }

    if (edge.dashed) {
      _drawDashedLine(canvas, start, end, paint);
    } else {
      canvas.drawPath(path, paint);
    }

    final tangentFrom = graph.horizontal
        ? Offset(midX, end.dy)
        : Offset(end.dx, midY);
    _drawArrowHead(canvas, tangentFrom, end, paint.color);

    if (edge.label.isNotEmpty) {
      _drawLabelPill(canvas, Offset(midX, midY), edge.label);
    }
  }

  void _paintNode(Canvas canvas, Rect rect, MermaidNode node) {
    final fill = Paint()
      ..color = scheme.surfaceContainerHigh
      ..style = PaintingStyle.fill;
    final border = Paint()
      ..color = scheme.primary.withValues(alpha: 0.65)
      ..strokeWidth = 1.4
      ..style = PaintingStyle.stroke;

    switch (node.shape) {
      case MermaidNodeShape.startEnd:
        final r = math.min(rect.width, rect.height) / 2;
        canvas.drawCircle(
          rect.center,
          r,
          Paint()..color = scheme.primary,
        );
        return;
      case MermaidNodeShape.diamond:
        final path = Path()
          ..moveTo(rect.center.dx, rect.top)
          ..lineTo(rect.right, rect.center.dy)
          ..lineTo(rect.center.dx, rect.bottom)
          ..lineTo(rect.left, rect.center.dy)
          ..close();
        canvas.drawPath(path, fill);
        canvas.drawPath(path, border);
      case MermaidNodeShape.circle:
        final r = math.min(rect.width, rect.height) / 2;
        canvas.drawCircle(rect.center, r, fill);
        canvas.drawCircle(rect.center, r, border);
      case MermaidNodeShape.rect:
        final rrect = RRect.fromRectAndRadius(rect, const Radius.circular(4));
        canvas.drawRRect(rrect, fill);
        canvas.drawRRect(rrect, border);
      case MermaidNodeShape.rounded:
        final rrect = RRect.fromRectAndRadius(rect, const Radius.circular(12));
        canvas.drawRRect(rrect, fill);
        canvas.drawRRect(rrect, border);
    }

    final tp = _mermaidLabel(
      node.label,
      _mermaidNodeStyle.copyWith(color: scheme.onSurface),
      textScaler,
      textDirection,
      maxLines: 2,
      maxWidth: _nodeLabelWidth(rect.width, node.shape),
    );
    tp.paint(
      canvas,
      Offset(
        rect.center.dx - tp.width / 2,
        rect.center.dy - tp.height / 2,
      ),
    );
    tp.dispose();
  }

  void _drawArrowHead(Canvas canvas, Offset from, Offset to, Color color) {
    final angle = math.atan2(to.dy - from.dy, to.dx - from.dx);
    const arrowLen = 8.0;
    const arrowSpread = 0.45;
    final p1 = Offset(
      to.dx - arrowLen * math.cos(angle - arrowSpread),
      to.dy - arrowLen * math.sin(angle - arrowSpread),
    );
    final p2 = Offset(
      to.dx - arrowLen * math.cos(angle + arrowSpread),
      to.dy - arrowLen * math.sin(angle + arrowSpread),
    );
    final path = Path()
      ..moveTo(to.dx, to.dy)
      ..lineTo(p1.dx, p1.dy)
      ..lineTo(p2.dx, p2.dy)
      ..close();
    canvas.drawPath(path, Paint()..color = color);
  }

  void _drawDashedLine(Canvas canvas, Offset p1, Offset p2, Paint paint) {
    final dist = (p2 - p1).distance;
    if (dist <= 0) return;
    const dash = 5.0;
    const gap = 4.0;
    final dx = (p2.dx - p1.dx) / dist;
    final dy = (p2.dy - p1.dy) / dist;
    var cur = 0.0;
    while (cur < dist) {
      final end = math.min(cur + dash, dist);
      canvas.drawLine(
        Offset(p1.dx + dx * cur, p1.dy + dy * cur),
        Offset(p1.dx + dx * end, p1.dy + dy * end),
        paint,
      );
      cur += dash + gap;
    }
  }

  void _drawLabelPill(Canvas canvas, Offset center, String text) {
    final tp = _mermaidLabel(
      text,
      _mermaidEdgeStyle.copyWith(color: scheme.primary),
      textScaler,
      textDirection,
      maxLines: 1,
      maxWidth: 140 * math.max(1.0, textScaler.scale(10.5) / 10.5),
    );
    final rect = Rect.fromCenter(
      center: center,
      width: tp.width + 10,
      height: tp.height + 4,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(rect, const Radius.circular(6)),
      Paint()..color = scheme.surfaceContainerLowest.withValues(alpha: 0.92),
    );
    tp.paint(
      canvas,
      Offset(center.dx - tp.width / 2, center.dy - tp.height / 2),
    );
    tp.dispose();
  }

  @override
  bool shouldRepaint(covariant _MermaidPainter oldDelegate) =>
      oldDelegate.graph != graph ||
      oldDelegate.layout != layout ||
      oldDelegate.scheme != scheme ||
      oldDelegate.textScaler != textScaler ||
      oldDelegate.textDirection != textDirection;
}

class _LatexNodeView extends StatelessWidget {
  const _LatexNodeView(this.node, this.size);

  final LatexNode node;
  final double size;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final baseStyle = TextStyle(
      fontFamily: 'Noto Sans Math',
      fontFamilyFallback: const ['Google Sans'],
      fontSize: size,
      height: 1.2,
      color: scheme.onSurface,
    );

    return switch (node) {
      LatexText(:final text, :final italic, :final bold) => Text(
        text,
        style: baseStyle.copyWith(
          fontStyle: italic ? FontStyle.italic : FontStyle.normal,
          fontWeight: bold ? FontWeight.w700 : FontWeight.w400,
        ),
      ),
      LatexSeq(:final children) => Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [for (final child in children) _LatexNodeView(child, size)],
      ),
      LatexFrac(:final numerator, :final denominator) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4),
        child: IntrinsicWidth(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.only(bottom: 2),
                child: _LatexNodeView(numerator, size * 0.86),
              ),
              Container(
                height: 1.2,
                constraints: const BoxConstraints(minWidth: 16),
                color: scheme.onSurface.withValues(alpha: 0.85),
              ),
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: _LatexNodeView(denominator, size * 0.86),
              ),
            ],
          ),
        ),
      ),
      LatexSqrt(:final radicand, :final index) => Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          if (index != null)
            Transform.translate(
              offset: Offset(3, -size * 0.3),
              child: _LatexNodeView(index, size * 0.65),
            ),
          Text('√', style: baseStyle.copyWith(fontSize: size * 1.18)),
          Container(
            decoration: BoxDecoration(
              border: Border(
                top: BorderSide(
                  color: scheme.onSurface.withValues(alpha: 0.85),
                  width: 1.15,
                ),
              ),
            ),
            padding: const EdgeInsets.fromLTRB(3, 2, 3, 0),
            child: _LatexNodeView(radicand, size * 0.94),
          ),
        ],
      ),
      LatexScript(:final base, :final sup, :final sub) => Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          _LatexNodeView(base, size),
          Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (sup != null)
                Transform.translate(
                  offset: Offset(0, -size * 0.16),
                  child: _LatexNodeView(sup, size * 0.72),
                ),
              if (sub != null)
                Transform.translate(
                  offset: Offset(0, size * 0.16),
                  child: _LatexNodeView(sub, size * 0.72),
                ),
            ],
          ),
        ],
      ),
      LatexBigOp(:final symbol, :final lower, :final upper) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (upper != null) _LatexNodeView(upper, size * 0.68),
            Text(
              symbol,
              style: baseStyle.copyWith(
                fontSize: symbol == 'lim' ? size * 0.95 : size * 1.55,
                height: 1.05,
              ),
            ),
            if (lower != null) _LatexNodeView(lower, size * 0.68),
          ],
        ),
      ),
      LatexAccent(:final accent, :final base, :final below) => below
          ? Container(
              decoration: BoxDecoration(
                border: Border(
                  bottom: BorderSide(
                    color: scheme.onSurface.withValues(alpha: 0.85),
                    width: 1.15,
                  ),
                ),
              ),
              child: _LatexNodeView(base, size),
            )
          : Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Transform.translate(
                  offset: Offset(0, size * 0.22),
                  child: Text(
                    accent,
                    style: baseStyle.copyWith(
                      fontSize: size * 0.72,
                      height: 0.75,
                    ),
                  ),
                ),
                _LatexNodeView(base, size),
              ],
            ),
      LatexMatrix(:final rows, :final leftDelim, :final rightDelim) =>
        _LatexMatrixView(
          rows: rows,
          leftDelim: leftDelim,
          rightDelim: rightDelim,
          baseStyle: baseStyle,
          size: size,
        ),
    };
  }
}

class _LatexMatrixView extends StatelessWidget {
  const _LatexMatrixView({
    required this.rows,
    required this.leftDelim,
    required this.rightDelim,
    required this.baseStyle,
    required this.size,
  });

  final List<List<LatexNode>> rows;
  final String leftDelim;
  final String rightDelim;
  final TextStyle baseStyle;
  final double size;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        if (leftDelim.isNotEmpty)
          Text(
            leftDelim,
            style: baseStyle.copyWith(
              fontSize: size * math.max(1.4, rows.length * 0.85),
              fontWeight: FontWeight.w200,
            ),
          ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final row in rows)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 2),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (var c = 0; c < row.length; c++) ...[
                        if (c > 0) const SizedBox(width: 12),
                        _LatexNodeView(row[c], size * 0.9),
                      ],
                    ],
                  ),
                ),
            ],
          ),
        ),
        if (rightDelim.isNotEmpty)
          Text(
            rightDelim,
            style: baseStyle.copyWith(
              fontSize: size * math.max(1.4, rows.length * 0.85),
              fontWeight: FontWeight.w200,
            ),
          ),
      ],
    );
  }
}
