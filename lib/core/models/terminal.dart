/// Live DEC private modes observed in a terminal's PTY output stream.
/// Preserved across local display clears and tab switches so key encoding
/// (application cursor keys, bracketed paste, etc.) stays in sync with the PTY.
class TerminalPtyModes {
  const TerminalPtyModes({
    this.applicationCursorKeys = false,
    this.bracketedPaste = false,
    this.cursorVisible = true,
    this.mouseReporting = false,
    this.sgrMouse = false,
    this.altScreenActive = false,
  });

  final bool applicationCursorKeys;
  final bool bracketedPaste;
  final bool cursorVisible;
  final bool mouseReporting;
  final bool sgrMouse;
  final bool altScreenActive;

  TerminalPtyModes copyWith({
    bool? applicationCursorKeys,
    bool? bracketedPaste,
    bool? cursorVisible,
    bool? mouseReporting,
    bool? sgrMouse,
    bool? altScreenActive,
  }) => TerminalPtyModes(
    applicationCursorKeys:
        applicationCursorKeys ?? this.applicationCursorKeys,
    bracketedPaste: bracketedPaste ?? this.bracketedPaste,
    cursorVisible: cursorVisible ?? this.cursorVisible,
    mouseReporting: mouseReporting ?? this.mouseReporting,
    sgrMouse: sgrMouse ?? this.sgrMouse,
    altScreenActive: altScreenActive ?? this.altScreenActive,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is TerminalPtyModes &&
          applicationCursorKeys == other.applicationCursorKeys &&
          bracketedPaste == other.bracketedPaste &&
          cursorVisible == other.cursorVisible &&
          mouseReporting == other.mouseReporting &&
          sgrMouse == other.sgrMouse &&
          altScreenActive == other.altScreenActive;

  @override
  int get hashCode => Object.hash(
    applicationCursorKeys,
    bracketedPaste,
    cursorVisible,
    mouseReporting,
    sgrMouse,
    altScreenActive,
  );
}

class TerminalSession {
  const TerminalSession({
    required this.terminalId,
    this.pid,
    this.title = 'Terminal',
    this.cwd = '',
    this.workspaceUri = '',
    this.output = '',
    this.exitCode,
    this.ptyModes = const TerminalPtyModes(),
  });

  final String terminalId;
  final int? pid;
  final String title;
  final String cwd;
  final String workspaceUri;
  final String output;
  final int? exitCode;
  final TerminalPtyModes ptyModes;

  TerminalSession copyWith({
    String? title,
    String? cwd,
    String? output,
    int? exitCode,
    TerminalPtyModes? ptyModes,
  }) =>
      TerminalSession(
        terminalId: terminalId,
        pid: pid,
        title: title ?? this.title,
        cwd: cwd ?? this.cwd,
        workspaceUri: workspaceUri,
        output: output ?? this.output,
        exitCode: exitCode ?? this.exitCode,
        ptyModes: ptyModes ?? this.ptyModes,
      );

  factory TerminalSession.fromJson(Map<String, dynamic> json) => TerminalSession(
        terminalId: json['terminalId']?.toString() ?? '',
        pid: (json['pid'] as num?)?.toInt(),
        title: (json['title'] as String?)?.isNotEmpty == true
            ? json['title'] as String
            : 'Terminal',
        cwd: json['cwd']?.toString() ?? '',
        workspaceUri: json['workspaceUri']?.toString() ?? '',
      );
}
