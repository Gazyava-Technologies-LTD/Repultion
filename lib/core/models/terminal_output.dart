import 'dart:convert';

import '../diag_reporter.dart';

/// Decodes the byte stream of one terminal, including split UTF-8 characters.
class TerminalOutputDecoder {
  final _output = StringBuffer();
  late ByteConversionSink _utf8 = _newSink();
  List<int> _replay = const [];
  int _matched = 0;

  ByteConversionSink _newSink() =>
      const Utf8Decoder(allowMalformed: true)
          .startChunkedConversion(StringConversionSink.fromStringSink(_output));

  /// Defers publishing a matching prefix until the subscription either
  /// replays the whole retained history or proves to be a continuation.
  void expectReplay(String retainedOutput) {
    _replay = utf8.encode(retainedOutput);
  }

  String add(String base64Chunk) {
    final List<int> bytes;
    try {
      bytes = base64Decode(base64Chunk);
    } on FormatException {
      reportCaughtError(
        'TERMINAL_OUTPUT',
        const FormatException('Invalid base64 terminal output'),
      );
      return '';
    }

    var offset = 0;
    if (_replay.isNotEmpty) {
      while (offset < bytes.length &&
          _matched < _replay.length &&
          bytes[offset] == _replay[_matched]) {
        offset++;
        _matched++;
      }
      if (_matched == _replay.length) {
        // Reset any incomplete rune from before the interruption. Seed the
        // new decoder with the replay before emitting the suffix, so a BOM
        // within the stream is preserved.
        _utf8 = _newSink();
        _utf8.add(_replay);
        _output.clear();
        _clearReplay();
      } else if (offset == bytes.length) {
        return '';
      } else {
        _decodeMatchedPrefix();
      }
    }
    _utf8.addSlice(bytes, offset, bytes.length, false);
    return _takeOutput();
  }

  /// If the subscription ends during a partial match, keep those bytes.
  String finishReplay() {
    _decodeMatchedPrefix();
    return _takeOutput();
  }

  void _decodeMatchedPrefix() {
    if (_matched > 0) _utf8.addSlice(_replay, 0, _matched, false);
    _clearReplay();
  }

  void _clearReplay() {
    _replay = const [];
    _matched = 0;
  }

  String _takeOutput() {
    final text = _output.toString();
    _output.clear();
    return text;
  }
}

final _csi = RegExp(r'\x1B\[([0-?]*[ -/]*)([@-~])?');
const _escape = 0x1b;
const _oscLimit = 8 * 1024;

typedef TerminalEscape = ({
  int end,
  bool incomplete,
  String? command,
  String params,
  int? oscBytes,
});

/// Scans a CSI or OSC sequence starting at [start]. When [oscBytes] is
/// supplied, [start] points to the unscanned portion of an ongoing OSC.
TerminalEscape scanTerminalEscape(String text, int start, {int? oscBytes}) {
  if (oscBytes != null) return _scanOsc(text, start, oscBytes);
  if (start + 1 == text.length) {
    return _escapeEnd(text.length, incomplete: true);
  }
  switch (text.codeUnitAt(start + 1)) {
    case 0x5b: // [
      final match = _csi.matchAsPrefix(text, start)!;
      final command = match[2];
      if (command != null) {
        return (
          end: match.end,
          incomplete: false,
          command: command,
          params: match[1]!,
          oscBytes: null,
        );
      }
      if (match.end == text.length) {
        return _escapeEnd(match.end, incomplete: true);
      }
    case 0x5d: // ]
      return _scanOsc(text, start + 2, 0);
    case 0x5c: // Standalone string terminator.
      return _escapeEnd(start + 2);
  }
  return _escapeEnd(start + 1);
}

TerminalEscape _escapeEnd(int end, {bool incomplete = false, int? oscBytes}) =>
    (
      end: end,
      incomplete: incomplete,
      command: null,
      params: '',
      oscBytes: oscBytes,
    );

TerminalEscape _scanOsc(String text, int offset, int bytes) {
  while (offset < text.length && bytes < _oscLimit) {
    final unit = text.codeUnitAt(offset);
    switch (unit) {
      case 0x07: // BEL
      case 0x18: // CAN
      case 0x1a: // SUB
        return _escapeEnd(offset + 1);
      case _escape:
        if (offset + 1 == text.length) {
          return _escapeEnd(offset, incomplete: true, oscBytes: bytes);
        }
        // ESC starts the next control unless it forms ST (ESC backslash).
        return _escapeEnd(
          text.codeUnitAt(offset + 1) == 0x5c ? offset + 2 : offset,
        );
    }
    final pair =
        _isHighSurrogate(unit) &&
        offset + 1 < text.length &&
        _isLowSurrogate(text.codeUnitAt(offset + 1));
    final width = pair
        ? 4
        : unit < 0x80
        ? 1
        : unit < 0x800
        ? 2
        : 3;
    if (bytes + width > _oscLimit) return _escapeEnd(offset);
    bytes += width;
    offset += pair ? 2 : 1;
  }
  return bytes == _oscLimit
      ? _escapeEnd(offset)
      : _escapeEnd(offset, incomplete: true, oscBytes: bytes);
}

bool _isHighSurrogate(int unit) => unit >= 0xd800 && unit <= 0xdbff;
bool _isLowSurrogate(int unit) => unit >= 0xdc00 && unit <= 0xdfff;

/// Drops old terminal output at a line break when possible. A long line
/// without a break is cut at a complete character or ANSI control boundary.
String trimTerminalBuffer(String text, {int max = 100000, int keep = 80000}) {
  assert(keep >= 0 && keep <= max);
  if (text.length <= max) return text;

  final target = text.length - keep;
  var lineBreak = text.indexOf('\n', target);
  var cut = lineBreak < 0 ? target : lineBreak + 1;
  var start = text.indexOf('\x1b');
  while (start >= 0 && start < cut) {
    final sequence = scanTerminalEscape(text, start);
    final end = sequence.incomplete ? text.length : sequence.end;
    if (cut < end) {
      // Retain a pending control so a later chunk can still complete it.
      if (sequence.incomplete && text.length - start <= max) {
        return text.substring(start);
      }
      if (lineBreak >= 0) lineBreak = text.indexOf('\n', end);
      cut = lineBreak < 0 ? end : lineBreak + 1;
    }
    start = text.indexOf('\x1b', end);
  }
  if (cut < text.length &&
      _isLowSurrogate(text.codeUnitAt(cut)) &&
      _isHighSurrogate(text.codeUnitAt(cut - 1))) {
    cut++;
  }
  return text.substring(cut);
}
