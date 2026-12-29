import 'dart:async';
import 'dart:convert';

import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/session.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/ansi_terminal_view.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _TerminalReviewController extends HermeticTestController {
  _TerminalReviewController({
    required super.backend,
    this.rpcHandler,
  });

  Future<Map<String, dynamic>> Function(
    String method,
    Map<String, dynamic> body,
  )?
  rpcHandler;

  final List<({String method, Map<String, dynamic> body})> calls = [];

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    final copy = Map<String, dynamic>.from(body);
    calls.add((method: method, body: copy));
    if (rpcHandler != null) return rpcHandler!(method, copy);
    return const {};
  }

  void seedTerminal(String id, {String title = 'bash'}) {
    terminalController.sessionsById[id] = TerminalSession(
      terminalId: id,
      title: title,
    );
    terminalController.selectTerminal(id);
    notifyListeners();
  }

  void pushTerminalOutput(String id, String text) {
    final slices = <ChangeSlice>{};
    terminalController.applyTerminalEvent(
      'term_$id',
      {'output': base64Encode(utf8.encode(text))},
      slices,
    );
    notifyListeners();
  }

  @override
  Future<void> refreshConversations() async {}
  @override
  Future<void> refreshServerSettings() async {}
  @override
  Future<void> refreshAuthAndProfile() async {}
  @override
  Future<void> refreshModels() async {}
  @override
  Future<void> refreshWorkspaces() async {}
  @override
  Future<void> refreshMcpServers() async {}
  @override
  Future<void> refreshCustomizations() async {}
  @override
  Future<void> refreshPlugins() async {}
  @override
  Future<void> refreshTerminals() async {}
  @override
  Future<void> refreshTriggersAndSidecars() async {}
  @override
  Future<void> refreshRemotes() async {}
  @override
  Future<void> refreshPluginUpdates() async {}
  @override
  Future<void> checkBackendUpdates({bool silent = false}) async {}
  @override
  Future<void> refreshActiveDiffs() async {}
}

String _renderMain(String raw) => parseAnsiToTextSpans(
  raw,
  liveTerminal: true,
  baseStyle: const TextStyle(),
  isDark: true,
).map((s) => s.text).join();

List<String> _visibleLines(WidgetTester tester) => tester
    .widgetList<RichText>(
      find.descendant(
        of: find.byType(AnsiTerminalView),
        matching: find.byType(RichText),
      ),
    )
    .map((t) => t.text.toPlainText().replaceAll('\u200b', '').trimRight())
    .toList();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('PR #23 review — Terminal (items 26-28)', () {
    test(
      'Item 26: partial ACK retains remaining UTF-8 bytes, timeout synchronizes idempotently, and out-of-range ACK pauses input',
      () async {
        final backend = FakeNativeBackend(
          nativeLoaded: false,
          serverState: 'running',
        );
        final receivedBytes = <int>[];
        var partialOnce = true;

        final ctrl = _TerminalReviewController(
          backend: backend,
          rpcHandler: (method, body) async {
            if (method == 'SendTerminalInput') {
              final raw = base64Decode(body['input'] as String);
              final offset = body['inputOffset'] as int;
              if (partialOnce) {
                partialOnce = false;
                // Acknowledge only the first byte ('a').
                receivedBytes.add(raw[0]);
                return {'ackedOffset': offset + 1};
              }
              final skip = (receivedBytes.length - offset).clamp(0, raw.length);
              receivedBytes.addAll(raw.sublist(skip));
              return {'ackedOffset': receivedBytes.length};
            }
            return const {};
          },
        );
        addTearDown(ctrl.dispose);
        await ctrl.initialize();
        ctrl.seedTerminal('t1');
        ctrl.calls.clear();

        // 1. Partial ACK on 'abc': first call acks 1 byte, client must automatically send 'bc' at offset 1.
        await ctrl.sendTerminalInput('t1', 'abc');
        await ctrl.sendTerminalInput('t1', 'Z');
        expect(utf8.decode(receivedBytes), 'abcZ');
        final inputCalls = ctrl.calls
            .where((c) => c.method == 'SendTerminalInput')
            .toList();
        expect(inputCalls.length, 3);
        expect(inputCalls[0].body['inputOffset'], 0);
        expect(utf8.decode(base64Decode(inputCalls[0].body['input'] as String)), 'abc');
        expect(inputCalls[1].body['inputOffset'], 1);
        expect(utf8.decode(base64Decode(inputCalls[1].body['input'] as String)), 'bc');
        expect(inputCalls[2].body['inputOffset'], 3);
        expect(utf8.decode(base64Decode(inputCalls[2].body['input'] as String)), 'Z');

        // 2. Partial ACK right in the middle of a 2-byte UTF-8 character ('Ж' = [0xD0, 0x96]).
        ctrl.calls.clear();
        partialOnce = true;
        await ctrl.sendTerminalInput('t1', 'Ж');
        expect(utf8.decode(receivedBytes), 'abcZЖ');
        final utf8Calls = ctrl.calls
            .where((c) => c.method == 'SendTerminalInput')
            .toList();
        expect(utf8Calls.length, 2);
        expect(base64Decode(utf8Calls[0].body['input'] as String), [0xD0, 0x96]);
        expect(base64Decode(utf8Calls[1].body['input'] as String), [0x96]);
        expect(utf8Calls[1].body['inputOffset'], 5);

        // 3. Timeout on 'cmd\n' (server actually accepted it before response timed out).
        // Next input 'Z' must NOT send just 'Z' at offset 0 of the same streamId;
        // it must send the buffered 'cmd\nZ' at the last ackedOffset so server dedups 'cmd\n'.
        ctrl.seedTerminal('t2');
        ctrl.calls.clear();
        final serverBufT2 = <int>[];
        var timeoutFirst = true;
        ctrl.rpcHandler = (method, body) async {
          if (method == 'SendTerminalInput') {
            final raw = base64Decode(body['input'] as String);
            final offset = body['inputOffset'] as int;
            final skip = (serverBufT2.length - offset).clamp(0, raw.length);
            serverBufT2.addAll(raw.sublist(skip));
            if (timeoutFirst) {
              timeoutFirst = false;
              throw TimeoutException('SendTerminalInput timed out');
            }
            return {'ackedOffset': serverBufT2.length};
          }
          return const {};
        };

        await ctrl.sendTerminalInput('t2', 'cmd\n');
        await ctrl.sendTerminalInput('t2', 'Z');
        // Server received 'cmd\n' ONCE (no duplicate execution!) followed by 'Z'.
        expect(utf8.decode(serverBufT2), 'cmd\nZ');
        final t2Calls = ctrl.calls
            .where((c) => c.method == 'SendTerminalInput')
            .toList();
        expect(t2Calls.length, 2);
        expect(t2Calls[1].body['inputStreamId'], t2Calls[0].body['inputStreamId']);
        expect(t2Calls[1].body['inputOffset'], 0);
        expect(
          utf8.decode(base64Decode(t2Calls[1].body['input'] as String)),
          'cmd\nZ',
        );

        // 4. Out-of-range ackedOffset pauses input with a clear error.
        ctrl.seedTerminal('t3');
        ctrl.calls.clear();
        ctrl.rpcHandler = (method, body) async => {'ackedOffset': 999};
        await ctrl.sendTerminalInput('t3', 'hi');
        expect(ctrl.lastError, contains('outside'));
        ctrl.calls.clear();
        await ctrl.sendTerminalInput('t3', 'more');
        expect(
          ctrl.calls.where((c) => c.method == 'SendTerminalInput'),
          isEmpty,
        );
      },
    );

    testWidgets(
      'Item 27: Clear preserves live PTY modes (?1h and ?2004h) including after switching terminal tabs',
      (tester) async {
        final backend = FakeNativeBackend(
          nativeLoaded: false,
          serverState: 'running',
        );
        final sent = <({String tid, String input})>[];
        final ctrl = _TerminalReviewController(
          backend: backend,
          rpcHandler: (method, body) async {
            if (method == 'SendTerminalInput') {
              sent.add((
                tid: body['terminalId'] as String,
                input: utf8.decode(base64Decode(body['input'] as String)),
              ));
              final rawLen = base64Decode(body['input'] as String).length;
              return {'ackedOffset': (body['inputOffset'] as int) + rawLen};
            }
            return const {};
          },
        );
        addTearDown(ctrl.dispose);
        await tester.runAsync(ctrl.initialize);

        // Mock clipboard for Ctrl+V bracketed paste check.
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, (call) async {
              if (call.method == 'Clipboard.getData') {
                return {'text': 'line1\nline2'};
              }
              return null;
            });
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(SystemChannels.platform, null);
        });

        ctrl.seedTerminal('t1', title: 'vim');
        ctrl.pushTerminalOutput('t1', '\x1b[?1h\x1b[?2004hhello world');
        ctrl.seedTerminal('t2', title: 'shell');
        ctrl.pushTerminalOutput('t2', 'plain shell');
        ctrl.selectTerminal('t1');

        await tester.pumpWidget(
          MaterialApp(
            theme: buildAgyTheme(
              seedColor: const Color(0xFF1A73E8),
              brightness: Brightness.dark,
            ),
            home: Scaffold(
              body: SizedBox(
                width: 720,
                height: 480,
                child: InspectorPanel(
                  controller: ctrl,
                  activeTab: InspectorTab.terminal,
                  onTabChanged: (_) {},
                  onClose: () {},
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Clear output of t1.
        ctrl.clearTerminalOutput('t1');
        await tester.pumpAndSettle();
        expect(ctrl.terminals.firstWhere((t) => t.terminalId == 't1').output, isEmpty);

        // Focus terminal and press ArrowUp + Ctrl+V -> must still send SS3 '\x1bOA' and bracketed paste!
        await tester.tap(find.byType(AnsiTerminalView));
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await tester.pump();
        expect(sent.last.input, '\x1bOA');

        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
        expect(sent.last.input, '\x1b[200~line1\rline2\x1b[201~');

        // Switch tab t1 -> t2 -> t1 (unmounts & remounts AnsiTerminalView for t1).
        ctrl.selectTerminal('t2');
        await tester.pumpAndSettle();
        ctrl.selectTerminal('t1');
        await tester.pumpAndSettle();

        await tester.tap(find.byType(AnsiTerminalView));
        await tester.pump();
        sent.clear();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await tester.pump();
        expect(sent.last.input, '\x1bOA');

        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
        expect(sent.last.input, '\x1b[200~line1\rline2\x1b[201~');
      },
    );

    testWidgets(
      'Item 28: scroll region CSI 2;3r and ESC D preserve outside rows and cursor column on primary and alternate screens',
      (tester) async {
        // Primary screen: rows 1..4 are HEAD, R2, R3, TAIL.
        // CSI 2;3r sets scroll region to rows 2..3 (1-based).
        // Move to row 3 col 1 (CSI 3;1H), send LF + 'C':
        // row 2 becomes R3, row 3 becomes C, row 4 MUST remain TAIL (not CAIL!).
        final primaryOut = _renderMain(
          'HEAD\nR2\nR3\nTAIL\x1b[2;3r\x1b[3;1H\nC',
        );
        expect(primaryOut, 'HEAD\nR3\nC\nTAIL');

        // ESC D (IND) on primary screen preserves cursor column and respects scroll region!
        // Start at row 2 col 4 (0-based col 3), ESC D moves to row 3 col 3 -> 'X' writes at col 3
        // and advances cursor to col 4; another ESC D scrolls region [2..3] up and stays at row 3
        // col 4 -> 'Y' writes at col 4 (4 leading spaces), leaving HEAD and TAIL intact!
        final primaryInd = _renderMain(
          'HEAD\n1234\nABCD\nTAIL\x1b[2;3r\x1b[2;4H\x1bDX\x1bDY',
        );
        expect(primaryInd, 'HEAD\nABCX\n    Y\nTAIL');

        // Alternate screen: same CSI 2;3r and ESC D behavior.
        await tester.pumpWidget(
          const MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 600,
                height: 400,
                child: AnsiTerminalView(
                  output:
                      '\x1b[?1049h'
                      '\x1b[1;1HHEAD'
                      '\x1b[2;1H1234'
                      '\x1b[3;1HABCD'
                      '\x1b[4;1HTAIL'
                      '\x1b[2;3r'
                      '\x1b[3;1H\nC'
                      '\x1b[2;4H\x1bDX',
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        final altLines = _visibleLines(tester);
        expect(altLines.take(4).toList(), ['HEAD', 'ABCD', 'C  X', 'TAIL']);
      },
    );
  });
}
