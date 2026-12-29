import 'dart:convert';
import 'dart:typed_data';

import '../diag_reporter.dart';
import 'terminal.dart';

/// Decodes the byte stream of one terminal, including split UTF-8 characters.
class TerminalOutputDecoder {
  final _output = StringBuffer();
  late final _utf8 = const Utf8Decoder(allowMalformed: true)
      .startChunkedConversion(StringConversionSink.fromStringSink(_output));

  String add(String base64Chunk) {
    final bytes = _decodeChunk(base64Chunk);
    return bytes == null ? '' : _addBytes(bytes);
  }

  String _addBytes(Uint8List bytes, [int start = 0]) {
    _utf8.addSlice(bytes, start, bytes.length, false);
    final text = _output.toString();
    _output.clear();
    return text;
  }
}

Uint8List? _decodeChunk(String base64Chunk) {
  try {
    return base64Decode(base64Chunk);
  } on FormatException {
    reportCaughtError(
      'TERMINAL_OUTPUT',
      const FormatException('Invalid base64 terminal output'),
    );
    return null;
  }
}

/// Preserves output across subscriptions to the same terminal.
class TerminalOutputBuffer {
  // At most three UTF-8 bytes per retained UTF-16 unit, plus an initial BOM
  // and a partial trailing character. Larger histories cannot start a replay.
  static const _maxReplayBytes = 3 * _maxTerminalBuffer + 6;
  BytesBuilder? _history = BytesBuilder();
  TerminalOutputDecoder _decoder = TerminalOutputDecoder();
  ({Uint8List bytes, String output})? _replay;
  int _matched = 0;
  TerminalPtyModes _modes = const TerminalPtyModes();
  TerminalPtyModes _baseModes = const TerminalPtyModes();
  String _modePendingEscape = '';
  int? _modePendingOscBytes;

  TerminalPtyModes get modes => _modes;

  /// Live PTY modes active at the start of the currently displayed output
  /// (updated to [modes] when [clearDisplay] discards prior text).
  TerminalPtyModes get baseModes => _baseModes;

  void _resetModeTracker() {
    _modes = const TerminalPtyModes();
    _modePendingEscape = '';
    _modePendingOscBytes = null;
  }

  void _scanModes(String text) {
    if (text.isEmpty) return;
    final raw = _modePendingEscape + text;
    _modePendingEscape = '';
    var offset = 0;
    while (offset < raw.length) {
      final escape = _modePendingOscBytes == null
          ? raw.indexOf('\x1b', offset)
          : offset;
      if (escape < 0) return;
      final sequence = scanTerminalEscape(
        raw,
        escape,
        oscBytes: _modePendingOscBytes,
      );
      _modePendingOscBytes = sequence.oscBytes;
      if (sequence.incomplete) {
        _modePendingEscape = raw.substring(
          _modePendingOscBytes == null ? escape : sequence.end,
        );
        return;
      }
      final command = sequence.command;
      if (command == '\x1bc') {
        _modes = const TerminalPtyModes();
      } else if ((command == 'h' || command == 'l') &&
          sequence.params.isNotEmpty &&
          sequence.params[0] == '?') {
        final enable = command == 'h';
        for (final rawMode in sequence.params.substring(1).split(';')) {
          final mode = int.tryParse(rawMode);
          if (mode == null) continue;
          if (mode == 25) {
            _modes = _modes.copyWith(cursorVisible: enable);
          } else if (mode == 1) {
            _modes = _modes.copyWith(applicationCursorKeys: enable);
          } else if (mode == 2004) {
            _modes = _modes.copyWith(bracketedPaste: enable);
          } else if (mode == 1000 || mode == 1002 || mode == 1003) {
            _modes = _modes.copyWith(mouseReporting: enable);
          } else if (mode == 1006) {
            _modes = _modes.copyWith(sgrMouse: enable);
          } else if (mode == 1049 || mode == 47 || mode == 1047) {
            _modes = _modes.copyWith(altScreenActive: enable);
          }
        }
      }
      offset = sequence.end;
    }
  }

  void expectReplay(String output) {
    if (_replay != null) return;
    final history = _history;
    if (history != null && history.isNotEmpty) {
      _replay = (bytes: history.toBytes(), output: output);
    }
  }

  String append(String output, String base64Chunk) {
    final bytes = _decodeChunk(base64Chunk);
    if (bytes == null || bytes.isEmpty) return output;
    final replay = _replay;
    if (replay != null) {
      var offset = 0;
      while (offset < bytes.length &&
          _matched + offset < replay.bytes.length &&
          bytes[offset] == replay.bytes[_matched + offset]) {
        offset++;
      }
      if (_matched + offset == replay.bytes.length) {
        // Rebuild the decoder at the replay boundary, including a possible
        // partial UTF-8 character, and discard provisional bytes and display.
        _decoder = TerminalOutputDecoder();
        final replayedText = _decoder._addBytes(replay.bytes);
        _resetModeTracker();
        _scanModes(replayedText);
        _history = BytesBuilder()..add(replay.bytes);
        _clearReplay();
        _remember(Uint8List.sublistView(bytes, offset));
        final tailText = _decoder._addBytes(bytes, offset);
        _scanModes(tailText);
        return trimTerminalBuffer(replay.output + tailText);
      }
      if (offset == bytes.length) {
        _matched += offset;
        // Show a possible prompt immediately while the replay is ambiguous.
        _remember(bytes);
        final chunkText = _decoder._addBytes(bytes);
        _scanModes(chunkText);
        return trimTerminalBuffer(output + chunkText);
      }
      // The bytes already shown were part of a continuation.
      _clearReplay();
    }
    _remember(bytes);
    final chunkText = _decoder._addBytes(bytes);
    _scanModes(chunkText);
    return trimTerminalBuffer(output + chunkText);
  }

  void finishReplay() {
    // The next subscription compares from the start of the same snapshot.
    _matched = 0;
  }

  /// Keeps replay matching intact and snapshots active PTY modes as the base
  /// state for subsequent output after the user clears the terminal display.
  void clearDisplay() {
    _baseModes = _modes;
    final replay = _replay;
    if (replay != null) _replay = (bytes: replay.bytes, output: '');
  }

  void _remember(Uint8List bytes) {
    final history = _history;
    if (history == null) return;
    if (history.length + bytes.length > _maxReplayBytes) {
      _history = null;
    } else {
      history.add(bytes);
    }
  }

  void _clearReplay() {
    _replay = null;
    _matched = 0;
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
    case 0x50: // P (DCS)
    case 0x58: // X (SOS)
    case 0x5e: // ^ (PM)
    case 0x5f: // _ (APC)
      // String controls end with ST like OSC; their body is never printed.
      return _scanOsc(text, start + 2, 0);
    case 0x5c: // Standalone string terminator.
      return _escapeEnd(start + 2);
    case final unit when unit >= 0x20 && unit <= 0x2f:
      // nF escapes such as charset designation `ESC ( B` carry one final byte.
      if (start + 2 >= text.length) {
        return _escapeEnd(text.length, incomplete: true);
      }
      return _escapeEnd(start + 3);
    case final unit when unit >= 0x30 && unit <= 0x7e:
      // Two-byte Fp/Fe/Fs escapes (`ESC 7`, `ESC 8`, `ESC M`, `ESC D`, ...).
      return (
        end: start + 2,
        incomplete: false,
        command: '\x1b${String.fromCharCode(unit)}',
        params: '',
        oscBytes: null,
      );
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

const _maxTerminalBuffer = 100000;

/// Drops old terminal output at a line break when possible. A long line
/// without a break is cut at a complete character or ANSI control boundary.
String trimTerminalBuffer(
  String text, {
  int max = _maxTerminalBuffer,
  int keep = 80000,
}) {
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
