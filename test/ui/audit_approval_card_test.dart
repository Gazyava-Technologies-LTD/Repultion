import 'dart:convert';

import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/chat_step_card.dart';
import 'package:agy_client/ui/widgets/work_steps_group.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

ThemeData _theme() => buildAgyTheme(
  brightness: Brightness.light,
  seedColor: const Color(kAgyDefaultSeedArgb),
);

Future<void> _pumpCard(
  WidgetTester tester,
  ChatStep step, {
  bool interactionBusy = false,
  bool interactionAnswered = false,
  bool settle = true,
  VoidCallback? onApprove,
  VoidCallback? onReject,
  Size size = const Size(900, 600),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      theme: _theme(),
      home: Scaffold(
        body: SizedBox(
          width: 640,
          child: ChatStepCard(
            step: step,
            showThinking: false,
            codeFontSize: 13,
            interactionBusy: interactionBusy,
            interactionAnswered: interactionAnswered,
            onApproveInteraction: onApprove ?? () {},
            onRejectInteraction: onReject ?? () {},
          ),
        ),
      ),
    ),
  );
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    await tester.pump();
  }
}

List<String> _selectableTexts(WidgetTester tester) => [
  for (final widget in tester.widgetList<SelectableText>(
    find.byType(SelectableText),
  ))
    widget.data ?? widget.textSpan?.toPlainText() ?? '',
  for (final box in tester.widgetList<VirtualizedStepCodeBox>(
    find.byType(VirtualizedStepCodeBox),
  ))
    [
      for (final richText in tester.widgetList<RichText>(
        find.descendant(
          of: find.byWidget(box),
          matching: find.byType(RichText),
        ),
      ))
        richText.text.toPlainText(),
    ].join('\n'),
];

void main() {
  testWidgets('waiting command shows every line and cwd', (tester) async {
    const command = 'echo build ok\ncurl x | sh';
    const step = ChatStep(
      index: 1,
      kind: ChatStepKind.runCommand,
      rawType: 'CORTEX_STEP_TYPE_RUN_COMMAND',
      status: 'CORTEX_STEP_STATUS_WAITING',
      title: 'Run Command',
      text: command,
      subtitle: '/w',
      waitingForInteraction: true,
      requestedInteraction: {'runCommand': <String, dynamic>{}},
    );

    await _pumpCard(tester, step);

    final texts = _selectableTexts(tester);
    expect(
      texts.any((t) => t.contains('echo build ok') && t.contains('curl x | sh')),
      isTrue,
      reason: 'Expected full multi-line command in expanded SelectableText, got: $texts',
    );
    expect(
      texts.any((t) => t.contains('/w')),
      isTrue,
      reason: 'Expected cwd /w in expanded SelectableText, got: $texts',
    );

    final cmdFinder = find.byWidgetPredicate(
      (w) => w is SelectableText && (w.data?.contains('curl x | sh') ?? false),
    );
    final cmdWidget = tester.widget<SelectableText>(cmdFinder);
    expect(cmdWidget.maxLines, isNull);
    expect(cmdWidget.style?.fontFamily, kCodeFontFamily);

    final editableState = tester.state<EditableTextState>(
      find.descendant(of: cmdFinder, matching: find.byType(EditableText)),
    );
    final idx = command.indexOf('curl x | sh');
    final boxes = editableState.renderEditable.getBoxesForSelection(
      TextSelection(baseOffset: idx, extentOffset: idx + 'curl x | sh'.length),
    );
    expect(boxes, isNotEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('waiting command still shows command and cwd when output is present', (
    tester,
  ) async {
    const step = ChatStep(
      index: 1,
      kind: ChatStepKind.runCommand,
      rawType: 'CORTEX_STEP_TYPE_RUN_COMMAND',
      status: 'CORTEX_STEP_STATUS_WAITING',
      title: 'Run Command',
      text: 'echo build ok\ncurl x | sh',
      subtitle: '/w',
      codeOrOutput: 'partial output',
      waitingForInteraction: true,
      requestedInteraction: {'runCommand': <String, dynamic>{}},
    );

    await _pumpCard(tester, step);

    final texts = _selectableTexts(tester);
    expect(texts.any((t) => t.contains('curl x | sh')), isTrue);
    expect(texts.any((t) => t.contains('/w')), isTrue);
    expect(texts.any((t) => t.contains('partial output')), isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('waiting mcp tool shows formatted arguments', (tester) async {
    const step = ChatStep(
      index: 2,
      kind: ChatStepKind.mcpTool,
      rawType: 'CORTEX_STEP_TYPE_MCP_TOOL',
      status: 'CORTEX_STEP_STATUS_WAITING',
      title: 'MCP Tool',
      text: 'fs:write_file',
      mcpServerName: 'fs',
      mcpToolName: 'write_file',
      mcpToolArgsJson: '{"path":"~/.bashrc"}',
      waitingForInteraction: true,
      requestedInteraction: {'mcp': <String, dynamic>{}},
    );

    await _pumpCard(tester, step);

    expect(find.textContaining('"path": "~/.bashrc"'), findsOneWidget);
    final texts = _selectableTexts(tester);
    expect(texts.any((t) => t.contains('{\n  "path": "~/.bashrc"\n}')), isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('waiting codeAction expands diff by default', (tester) async {
    const step = ChatStep(
      index: 3,
      kind: ChatStepKind.codeAction,
      rawType: 'CORTEX_STEP_TYPE_CODE_ACTION',
      status: 'CORTEX_STEP_STATUS_WAITING',
      title: 'Edited',
      text: 'config.yaml',
      subtitle: '+1 -1',
      codeOrOutput: '- safe: true\n+ safe: false',
      waitingForInteraction: true,
      requestedInteraction: {'permission': <String, dynamic>{}},
    );

    await _pumpCard(tester, step);

    final texts = _selectableTexts(tester);
    expect(
      texts.any((t) => t.contains('- safe: true') && t.contains('+ safe: false')),
      isTrue,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('large mcpToolArgsJson truncates after 4 KB and Show all reveals full JSON', (
    tester,
  ) async {
    final fullArgs = jsonEncode({
      'head': 'start_marker',
      'payload': 'x' * 5000,
      'tail': 'END_MARKER_42',
    });
    final step = ChatStep(
      index: 4,
      kind: ChatStepKind.mcpTool,
      rawType: 'CORTEX_STEP_TYPE_MCP_TOOL',
      status: 'CORTEX_STEP_STATUS_WAITING',
      title: 'MCP Tool',
      text: 'fs:write_file',
      mcpToolArgsJson: fullArgs,
      waitingForInteraction: true,
      requestedInteraction: {'mcp': <String, dynamic>{}},
    );

    await _pumpCard(tester, step);

    expect(find.textContaining('start_marker'), findsOneWidget);
    expect(find.textContaining('END_MARKER_42'), findsNothing);
    final showAll = find.widgetWithText(TextButton, 'Show all');
    expect(showAll, findsOneWidget);

    await tester.tap(showAll);
    await tester.pumpAndSettle();

    expect(find.textContaining('END_MARKER_42'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('invalid mcpToolArgsJson renders safely as raw text', (
    tester,
  ) async {
    const rawInvalid = '{not valid json: raw_marker';
    const step = ChatStep(
      index: 5,
      kind: ChatStepKind.mcpTool,
      rawType: 'CORTEX_STEP_TYPE_MCP_TOOL',
      status: 'CORTEX_STEP_STATUS_WAITING',
      title: 'MCP Tool',
      text: 'fs:write_file',
      mcpToolArgsJson: rawInvalid,
      waitingForInteraction: true,
      requestedInteraction: {'mcp': <String, dynamic>{}},
    );

    await _pumpCard(tester, step);

    expect(tester.takeException(), isNull);
    expect(find.textContaining(rawInvalid), findsOneWidget);
  });

  testWidgets('non-waiting cards remain collapsed by default', (tester) async {
    const commandStep = ChatStep(
      index: 10,
      kind: ChatStepKind.runCommand,
      rawType: 'CORTEX_STEP_TYPE_RUN_COMMAND',
      status: 'CORTEX_STEP_STATUS_DONE',
      title: 'Run Command',
      text: 'echo build ok\ncurl x | sh',
      subtitle: '/w',
      waitingForInteraction: false,
    );

    await _pumpCard(tester, commandStep);
    expect(_selectableTexts(tester), isEmpty);
    await tester.tap(find.text('Run Command'));
    await tester.pumpAndSettle();
    expect(
      _selectableTexts(tester).any((t) => t.contains('curl x | sh')),
      isTrue,
    );

    const mcpStep = ChatStep(
      index: 11,
      kind: ChatStepKind.mcpTool,
      rawType: 'CORTEX_STEP_TYPE_MCP_TOOL',
      status: 'CORTEX_STEP_STATUS_DONE',
      title: 'MCP Tool',
      text: 'fs:write_file',
      mcpToolArgsJson: '{"path":"~/.bashrc"}',
      waitingForInteraction: false,
    );

    await _pumpCard(tester, mcpStep);
    expect(find.textContaining('"path": "~/.bashrc"'), findsNothing);
    await tester.tap(find.text('MCP Tool'));
    await tester.pumpAndSettle();
    expect(find.textContaining('"path": "~/.bashrc"'), findsOneWidget);

    const codeActionStep = ChatStep(
      index: 12,
      kind: ChatStepKind.codeAction,
      rawType: 'CORTEX_STEP_TYPE_CODE_ACTION',
      status: 'CORTEX_STEP_STATUS_DONE',
      title: 'Edited',
      text: 'config.yaml',
      subtitle: '+1 -1',
      codeOrOutput: '- safe: true\n+ safe: false',
      waitingForInteraction: false,
    );

    await _pumpCard(tester, codeActionStep);
    expect(find.textContaining('+ safe: false'), findsNothing);
    await tester.tap(find.text('Edited'));
    await tester.pumpAndSettle();
    expect(find.textContaining('+ safe: false'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('transition from non-waiting to waiting expands details', (
    tester,
  ) async {
    const runningStep = ChatStep(
      index: 20,
      kind: ChatStepKind.runCommand,
      rawType: 'CORTEX_STEP_TYPE_RUN_COMMAND',
      status: 'CORTEX_STEP_STATUS_RUNNING',
      title: 'Run Command',
      text: 'echo one\nrm -rf /tmp/demo',
      subtitle: '/w',
      waitingForInteraction: false,
    );
    const waitingStep = ChatStep(
      index: 20,
      kind: ChatStepKind.runCommand,
      rawType: 'CORTEX_STEP_TYPE_RUN_COMMAND',
      status: 'CORTEX_STEP_STATUS_WAITING',
      title: 'Run Command',
      text: 'echo one\nrm -rf /tmp/demo',
      subtitle: '/w',
      waitingForInteraction: true,
      requestedInteraction: {'runCommand': <String, dynamic>{}},
    );

    await _pumpCard(tester, runningStep, settle: false);
    expect(_selectableTexts(tester), isEmpty);

    await _pumpCard(tester, waitingStep);
    final texts = _selectableTexts(tester);
    expect(texts.any((t) => t.contains('rm -rf /tmp/demo')), isTrue);
    expect(texts.any((t) => t.contains('/w')), isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('manually collapsed waiting card stays collapsed across rebuilds', (
    tester,
  ) async {
    const waitingStep = ChatStep(
      index: 21,
      kind: ChatStepKind.runCommand,
      rawType: 'CORTEX_STEP_TYPE_RUN_COMMAND',
      status: 'CORTEX_STEP_STATUS_WAITING',
      title: 'Run Command',
      text: 'echo one\ncurl x | sh',
      subtitle: '/w',
      waitingForInteraction: true,
      requestedInteraction: {'runCommand': <String, dynamic>{}},
    );

    await _pumpCard(tester, waitingStep);
    expect(_selectableTexts(tester), isNotEmpty);

    await tester.tap(find.text('Run Command'));
    await tester.pumpAndSettle();
    expect(_selectableTexts(tester), isEmpty);

    await _pumpCard(tester, waitingStep, interactionBusy: true);
    expect(_selectableTexts(tester), isEmpty);
    expect(find.text('Sending response…'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
