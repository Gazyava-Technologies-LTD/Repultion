import 'package:material_ui/material_ui.dart';

import '../../core/agy_controller.dart';
import '../theme.dart' show agyFieldDecoration, kCodeFontFamily;

class TerminalPage extends StatefulWidget {
  const TerminalPage({super.key, required this.controller});

  final AgyController controller;

  @override
  State<TerminalPage> createState() => _TerminalPageState();
}

class _TerminalPageState extends State<TerminalPage> {
  final TextEditingController _cmdCtrl = TextEditingController();
  final FocusNode _commandFocus = FocusNode();
  final ScrollController _scrollCtrl = ScrollController();
  (AgyController, int, String?)? _draftSession;

  static final RegExp _ansiEscapeRe = RegExp(
    r'\x1B\[[0-?]*[ -/]*[@-~]|\x1B\][^\x07]*\x07',
  );

  @override
  void dispose() {
    _cmdCtrl.dispose();
    _commandFocus.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  Future<void> _sendLine() async {
    final ctrl = widget.controller;
    final active = ctrl.activeTerminal;
    if (active == null ||
        _draftSession != (ctrl, ctrl.terminalGeneration, active.terminalId)) {
      return;
    }
    final line = _cmdCtrl.text;
    _cmdCtrl.clear();
    ctrl.setTerminalDraft(active.terminalId, '');
    _commandFocus.requestFocus();
    await ctrl.sendTerminalInput(active.terminalId, '$line\r\n');
    if (!mounted) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted &&
          identical(widget.controller, ctrl) &&
          ctrl.activeTerminal?.terminalId == active.terminalId &&
          _scrollCtrl.hasClients) {
        _scrollCtrl.jumpTo(_scrollCtrl.position.maxScrollExtent);
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    return ListenableBuilder(
      listenable: Listenable.merge([
        ctrl.terminalChanges,
        ctrl.serverChanges,
        ctrl.settingsChanges,
      ]),
      builder: (context, _) => _buildTerminal(context, ctrl),
    );
  }

  Widget _buildTerminal(BuildContext context, AgyController ctrl) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final active = ctrl.activeTerminal;
    final draftSession = (ctrl, ctrl.terminalGeneration, active?.terminalId);
    if (_draftSession != draftSession) {
      _draftSession = draftSession;
      final draft = active == null ? '' : ctrl.terminalDraft(active.terminalId);
      _cmdCtrl.value = TextEditingValue(
        text: draft,
        selection: TextSelection.collapsed(offset: draft.length),
      );
    }
    final codeStyle = theme.textTheme.bodyMedium?.copyWith(
      fontFamily: kCodeFontFamily,
      fontFamilyFallback: const ['monospace'],
      fontSize: ctrl.settings.codeFontSize,
      height: 1.4,
      color: scheme.onSurface,
    );

    return Column(
      children: [
        _buildToolbar(context, ctrl),
        Expanded(
          child: active == null
              ? Center(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.terminal_rounded,
                          size: 28,
                          color: scheme.onSurfaceVariant,
                        ),
                        const SizedBox(height: 8),
                        Text(
                          'No active terminal sessions',
                          textAlign: TextAlign.center,
                          style: theme.textTheme.titleMedium,
                        ),
                        const SizedBox(height: 6),
                        Text(
                          'Create a PTY session managed by language_server.',
                          textAlign: TextAlign.center,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                )
              : Container(
                  width: double.infinity,
                  color: scheme.surfaceContainerLowest,
                  padding: const EdgeInsets.all(8),
                  child: SingleChildScrollView(
                    controller: _scrollCtrl,
                    child: SelectableText(
                      active.output.replaceAll(_ansiEscapeRe, ''),
                      style: codeStyle,
                    ),
                  ),
                ),
        ),
        if (active != null)
          Container(
            padding: const EdgeInsetsDirectional.fromSTEB(8, 4, 8, 4),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerLow,
              border: Border(top: Divider.createBorderSide(context)),
            ),
            child: Row(
              children: [
                Text(
                  '>',
                  style: codeStyle?.copyWith(
                    fontWeight: FontWeight.w700,
                    color: scheme.primary,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    controller: _cmdCtrl,
                    focusNode: _commandFocus,
                    onChanged: (text) =>
                        ctrl.setTerminalDraft(active.terminalId, text),
                    textAlignVertical: TextAlignVertical.center,
                    // Retain focus after the input action submits the command.
                    onEditingComplete: () {},
                    onSubmitted: (_) => _sendLine(),
                    style: codeStyle,
                    decoration: agyFieldDecoration(
                      context,
                      hintText: 'Type command and press Enter…',
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton.tonal(
                  onPressed: _sendLine,
                  child: const Text('Run'),
                ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _buildToolbar(BuildContext context, AgyController ctrl) {
    final scheme = Theme.of(context).colorScheme;
    final active = ctrl.activeTerminal;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        border: Border(bottom: Divider.createBorderSide(context)),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final create = TextButton.icon(
              onPressed: ctrl.serverStatus.isRunning
                  ? () => ctrl.createTerminal()
                  : null,
              icon: const Icon(Icons.add_rounded, size: 18),
              label: const Text('New terminal'),
            );
            final interrupt = active == null
                ? null
                : TextButton.icon(
                    onPressed: () =>
                        ctrl.sendTerminalInput(active.terminalId, '\x03'),
                    icon: const Icon(Icons.cancel_outlined, size: 16),
                    label: const Text('Ctrl+C'),
                  );
            if (ctrl.terminals.isEmpty) {
              return Align(
                alignment: AlignmentDirectional.centerStart,
                child: create,
              );
            }

            final sessions = SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (final terminal in ctrl.terminals)
                    Padding(
                      padding: const EdgeInsetsDirectional.only(end: 6),
                      child: InputChip(
                        selected: terminal.terminalId == active?.terminalId,
                        visualDensity: VisualDensity.compact,
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        tooltip: terminal.title,
                        label: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 200),
                          child: Text(
                            terminal.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        onSelected: (_) =>
                            ctrl.selectTerminal(terminal.terminalId),
                        onDeleted: () =>
                            ctrl.closeTerminal(terminal.terminalId),
                      ),
                    ),
                ],
              ),
            );

            final compact =
                constraints.maxWidth <
                184 + MediaQuery.textScalerOf(context).scale(220);
            if (compact) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  OverflowBar(
                    spacing: 8,
                    overflowSpacing: 4,
                    alignment: MainAxisAlignment.spaceBetween,
                    children: [create, ?interrupt],
                  ),
                  const SizedBox(height: 4),
                  sessions,
                ],
              );
            }
            return Row(
              children: [
                create,
                const SizedBox(width: 12),
                Expanded(child: sessions),
                ?interrupt,
              ],
            );
          },
        ),
      ),
    );
  }
}
