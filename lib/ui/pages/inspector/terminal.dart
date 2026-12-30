import '../../../l10n/strings.dart';
import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/models.dart';
import '../../theme.dart' show kCodeFontFamily;
import '../../widgets/ansi_terminal_view.dart';

import 'navigation.dart';

class InspectorTerminalTab extends StatelessWidget {
  const InspectorTerminalTab(this.ctrl, this.state, this.revision, {super.key});

  final AgyController ctrl;
  final InspectorSession state;
  final int revision;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([
      ctrl.terminalChanges,
      ctrl.conversationChanges,
      ctrl.workspaceChanges,
      ctrl.serverChanges,
      ctrl.settingsChanges,
    ]),
    builder: (context, _) => _buildContent(context),
  );

  Widget _buildContent(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final terms = ctrl.terminals;
    final active = ctrl.activeTerminal;
    final otherTerms = terms.where((t) => t.terminalId != active?.terminalId);
    final secondary = state.splitTerminalMode
        ? otherTerms
                  .where((t) => t.terminalId == state.secondaryTerminalId)
                  .firstOrNull ??
              otherTerms.firstOrNull
        : null;
    final generation = ctrl.terminalGeneration;

    bool canSend(String id) =>
        state.mounted &&
        state.activeTab == InspectorTab.terminal &&
        (state.isTerminalVisible?.call() ?? true) &&
        identical(state.controller, ctrl) &&
        state.terminalViewRevision == revision &&
        ctrl.terminalGeneration == generation &&
        ctrl.activeTerminalId == active?.terminalId &&
        ctrl.canSendTerminalInput(id);

    void send(String id, String input) {
      if (canSend(id)) ctrl.sendTerminalInput(id, input);
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
      child: Column(
        children: [
          toolbar(
            context,
            terms,
            active,
            secondary,
            otherTerms.firstOrNull,
            canSend,
            send,
          ),
          const SizedBox(height: 8),
          Expanded(
            child: active == null
                ? Material(
                    color: scheme.surfaceContainerLowest,
                    borderRadius: ExpressiveShape.radius(ExpressiveShape.large),
                    child: Center(
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Text(
                          context.tr('Tap New to open an interactive ANSI PTY terminal'),
                          textAlign: TextAlign.center,
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                      ),
                    ),
                  )
                : Row(
                    children: [
                      Expanded(
                        child: AnsiTerminalView(
                          key: ValueKey((ctrl, generation, active.terminalId)),
                          output: active.output,
                          initialModes: active.ptyModes,
                          searchRequests: state.terminalSearchRequests,
                          fontSize: ctrl.settings.codeFontSize - 0.5,
                          onSendInput: (seq) => send(active.terminalId, seq),
                          onResize: (cols, rows) {
                            if (canSend(active.terminalId)) {
                              ctrl.resizeTerminal(active.terminalId, cols, rows);
                            }
                          },
                        ),
                      ),
                      if (secondary != null) ...[
                        const SizedBox(width: 8),
                        Expanded(
                          child: AnsiTerminalView(
                            key: ValueKey((
                              ctrl,
                              generation,
                              secondary.terminalId,
                            )),
                            output: secondary.output,
                            initialModes: secondary.ptyModes,
                            fontSize: ctrl.settings.codeFontSize - 0.5,
                            onSendInput: (seq) =>
                                send(secondary.terminalId, seq),
                            onResize: (cols, rows) {
                              if (canSend(secondary.terminalId)) {
                                ctrl.resizeTerminal(
                                  secondary.terminalId,
                                  cols,
                                  rows,
                                );
                              }
                            },
                          ),
                        ),
                      ],
                    ],
                  ),
          ),
          if (active != null) ...[
            const SizedBox(height: 8),
            _TerminalCommandField(
              key: ValueKey((ctrl, generation, active.terminalId)),
              controller: ctrl,
              terminalId: active.terminalId,
              canSend: () => canSend(active.terminalId),
            ),
          ],
        ],
      ),
    );
  }

  Widget toolbar(
    BuildContext context,
    List<TerminalSession> terms,
    TerminalSession? active,
    TerminalSession? secondary,
    TerminalSession? firstOther,
    bool Function(String) canSend,
    void Function(String, String) send,
  ) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final labelStyle = theme.textTheme.labelMedium;
    final lineHeight = MediaQuery.textScalerOf(context)
        .scale(labelStyle?.fontSize ?? 12) *
        (labelStyle?.height ?? 1.33);
    return Row(
      children: [
        FilledButton.tonalIcon(
          onPressed: ctrl.serverStatus.isRunning ? ctrl.createTerminal : null,
          icon: const Icon(Symbols.add_rounded, size: 16),
          label: Text(context.tr('New')),
          style: FilledButton.styleFrom(visualDensity: VisualDensity.compact),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: SizedBox(
            height: lineHeight + 20,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: terms.length,
              separatorBuilder: (_, _) => const SizedBox(width: 6),
              itemBuilder: (context, i) {
                final t = terms[i];
                return InputChip(
                  visualDensity: VisualDensity.compact,
                  selected: t.terminalId == active?.terminalId,
                  label: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 180),
                    child: Text(
                      t.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: labelStyle,
                    ),
                  ),
                  tooltip: t.title,
                  onSelected: (_) {
                    if (t.terminalId != active?.terminalId) {
                      state.updatePanel(() {
                        state.terminalViewRevision++;
                        state.secondaryTerminalId =
                            t.terminalId == secondary?.terminalId
                            ? active?.terminalId
                            : secondary?.terminalId;
                      });
                    }
                    ctrl.selectTerminal(t.terminalId);
                  },
                  onDeleted: () => ctrl.closeTerminal(t.terminalId),
                );
              },
            ),
          ),
        ),
        if (terms.length >= 2)
          IconButton(
            tooltip: state.splitTerminalMode
                ? context.tr('Single terminal')
                : context.tr('Split terminals'),
            visualDensity: VisualDensity.compact,
            onPressed: () => state.updatePanel(() {
              state.terminalViewRevision++;
              state.splitTerminalMode = !state.splitTerminalMode;
              if (state.splitTerminalMode) {
                state.secondaryTerminalId = firstOther?.terminalId;
              }
            }),
            icon: Icon(
              Symbols.vertical_split_rounded,
              size: 17,
              color: state.splitTerminalMode ? scheme.primary : null,
            ),
          ),
        if (active != null) ...[
          IconButton(
            key: const ValueKey('terminal_find_button'),
            tooltip: context.tr('Find in terminal'),
            visualDensity: VisualDensity.compact,
            onPressed: () => state.terminalSearchRequests.value++,
            icon: const Icon(Symbols.search_rounded, size: 18),
          ),
          IconButton(
            key: const ValueKey('terminal_clear_button'),
            tooltip: context.tr('Clear terminal'),
            visualDensity: VisualDensity.compact,
            onPressed: active.output.isEmpty
                ? null
                : () => ctrl.clearTerminalOutput(active.terminalId),
            icon: const Icon(Symbols.clear_all_rounded, size: 18),
          ),
          IconButton(
            tooltip: context.tr('Send Ctrl+C'),
            visualDensity: VisualDensity.compact,
            onPressed: canSend(active.terminalId)
                ? () => send(active.terminalId, '\x03')
                : null,
            icon: const Icon(Symbols.stop_circle_rounded, size: 18),
          ),
        ],
      ],
    );
  }
}

class _TerminalCommandField extends StatefulWidget {
  const _TerminalCommandField({
    super.key,
    required this.controller,
    required this.terminalId,
    required this.canSend,
  });

  final AgyController controller;
  final String terminalId;
  final bool Function() canSend;

  @override
  State<_TerminalCommandField> createState() => _TerminalCommandFieldState();
}

class _TerminalCommandFieldState extends State<_TerminalCommandField> {
  late final _input = TextEditingController(
    text: widget.controller.terminalDraft(widget.terminalId),
  );

  final _focus = FocusNode();

  @override
  void dispose() {
    _input.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _send() {
    final text = _input.text;
    if (text.isEmpty || !widget.canSend()) return;
    widget.controller.setTerminalDraft(widget.terminalId, '');
    _input.clear();
    _focus.requestFocus();
    widget.controller.sendTerminalInput(widget.terminalId, '$text\r');
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final enabled = widget.canSend();
    return Material(
      color: scheme.surface,
      borderRadius: BorderRadius.circular(999),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 2, 6, 2),
        child: Row(
          children: [
            Text(
              '>',
              style: TextStyle(
                fontFamily: kCodeFontFamily,
                fontWeight: FontWeight.w700,
                color: scheme.primary,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: TextField(
                controller: _input,
                focusNode: _focus,
                enabled: enabled,
                onChanged: (text) {
                  if (widget.canSend()) {
                    widget.controller.setTerminalDraft(widget.terminalId, text);
                  }
                },
                onSubmitted: (_) => _send(),
                style: TextStyle(
                  fontFamily: kCodeFontFamily,
                  fontSize: widget.controller.settings.codeFontSize - 0.5,
                ),
                decoration: InputDecoration(
                  hintText: context.tr('Run command or click terminal above for direct TTY…'),
                  border: InputBorder.none,
                  isDense: true,
                ),
              ),
            ),
            IconButton(
              tooltip: context.tr('Run command'),
              visualDensity: VisualDensity.compact,
              onPressed: enabled ? _send : null,
              icon: const Icon(Symbols.arrow_upward_rounded, size: 18),
            ),
          ],
        ),
      ),
    );
  }
}
