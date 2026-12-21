const Set<String> kKeywords = {
  // C / C++ / C#
  'auto', 'bool', 'break', 'case', 'catch', 'char', 'class', 'const',
  'constexpr', 'continue', 'default', 'delete', 'do', 'double', 'else', 'enum',
  'explicit', 'export', 'extern', 'false', 'float', 'for', 'friend', 'goto',
  'if', 'inline', 'int', 'long', 'mutable', 'namespace', 'new', 'noexcept',
  'nullptr', 'operator', 'override', 'private', 'protected', 'public', 'return',
  'short', 'signed', 'sizeof', 'static', 'struct', 'switch', 'template', 'this',
  'throw', 'true', 'try', 'typedef', 'typename', 'union', 'unsigned', 'using',
  'virtual', 'void', 'volatile', 'while', 'final', 'sealed', 'abstract',
  'async', 'await', 'internal', 'readonly', 'ref', 'out', 'in', 'is', 'as',
  'var', 'object', 'string', 'decimal', 'byte', 'uint', 'ulong', 'ushort',
  // Dart / JS / TS
  'import', 'part', 'library', 'extends', 'implements', 'with', 'mixin', 'get',
  'set', 'late', 'required', 'super', 'yield', 'sync', 'factory', 'covariant',
  'function', 'let', 'typeof', 'instanceof', 'interface', 'type', 'declare',
  'from', 'null', 'undefined', 'of', 'package',
  // Rust
  'fn', 'pub', 'mod', 'use', 'crate', 'impl', 'trait', 'where', 'match', 'loop',
  'move', 'mut', 'unsafe', 'dyn', 'Self', 'self', 'Some', 'None', 'Ok', 'Err',
  // Python / Go
  'def', 'elif', 'except', 'finally', 'global', 'lambda', 'nonlocal', 'not',
  'or', 'and', 'pass', 'raise', 'True', 'False', 'func', 'go', 'defer',
  'chan', 'select', 'range', 'map', 'fallthrough',
};

final RegExp kTokenRe = RegExp(
  r'(//[^\n]*|#\s*(?:include|define|ifdef|ifndef|endif|pragma|if|else|elif)\b|"(?:\\.|[^"\\])*"|'
  r"'(?:\\.|[^'\\])*'|"
  r'@[A-Za-z_][A-Za-z0-9_]*|\b0[xX][0-9a-fA-F_]+\b|\b\d+(?:\.\d+)?\b|'
  r'\b[A-Za-z_][A-Za-z0-9_]*\b)',
);

final RegExp kNumberRe = RegExp(r'^(?:0[xX][0-9a-fA-F_]+|\d)');
