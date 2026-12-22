import 'dart:async';

import 'package:agy_client/core/agy_controller.dart';
import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/shell/banners.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/chat_step_card.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';

class _UiInteractionController extends AgyController {
  _UiInteractionController({required this.gate})
    : super(backend: FakeNativeBackend(serverState: 'running'));

  final Completer<Map<String, dynamic>> gate;
  int interactionCalls = 0;

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    if (method == 'GetCascadeTrajectory') {
      return const {'trajectoryId': 'traj-real-1'};
    }
    if (method == 'HandleCascadeUserInteraction') {
      interactionCalls++;
      return gate.future;
    }
    return const {};
  }
}

void main() {
  testWidgets(
    'Allow/Deny buttons disable while interaction RPC is in flight and errors appear in ShellBanner',
    (tester) async {
      final gate = Completer<Map<String, dynamic>>();
      final ctrl = _UiInteractionController(gate: gate);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      const step = ChatStep(
        index: 3,
        kind: ChatStepKind.runCommand,
        rawType: 'CORTEX_STEP_TYPE_RUN_COMMAND',
        status: 'CORTEX_STEP_STATUS_WAITING',
        title: 'Run Command',
        text: 'git status',
        waitingForInteraction: true,
        requestedInteraction: {'runCommand': <String, dynamic>{}},
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: buildAgyTheme(
            brightness: Brightness.light,
            seedColor: const Color(kAgyDefaultSeedArgb),
          ),
          home: Scaffold(
            body: ListenableBuilder(
              listenable: Listenable.merge([
                ctrl.shellChanges,
                ctrl.conversationChanges,
              ]),
              builder: (context, _) => Column(
                children: [
                  ShellBanner(ctrl),
                  ChatStepCard(
                    step: step,
                    showThinking: false,
                    codeFontSize: 13,
                    cascadeId: 'cascade-ui-1',
                    interactionBusy: ctrl.isInteractionPending(
                      'cascade-ui-1',
                      step.index,
                    ),
                    onApproveInteraction: () => unawaited(
                      ctrl.respondToInteraction(
                        cascadeId: 'cascade-ui-1',
                        stepIndex: step.index,
                        interactionPayload: {
                          'runCommand': {'confirm': true},
                        },
                      ),
                    ),
                    onRejectInteraction: () => unawaited(
                      ctrl.respondToInteraction(
                        cascadeId: 'cascade-ui-1',
                        stepIndex: step.index,
                        interactionPayload: {
                          'runCommand': {'confirm': false},
                        },
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.widgetWithText(FilledButton, 'Allow'));
      await tester.pump();

      final allowBtn = tester.widget<FilledButton>(
        find.widgetWithText(FilledButton, 'Allow'),
      );
      final denyBtn = tester.widget<TextButton>(
        find.widgetWithText(TextButton, 'Deny'),
      );
      expect(allowBtn.onPressed, isNull);
      expect(denyBtn.onPressed, isNull);
      expect(find.text('Sending response…'), findsOneWidget);

      await tester.tap(find.widgetWithText(FilledButton, 'Allow'));
      await tester.pump();
      expect(ctrl.interactionCalls, 1);

      gate.completeError(StateError('input not registered for step 3'));
      await tester.pumpAndSettle();

      expect(find.textContaining('input not registered for step 3'), findsOneWidget);
      final recoveredAllow = tester.widget<FilledButton>(
        find.widgetWithText(FilledButton, 'Allow'),
      );
      expect(recoveredAllow.onPressed, isNotNull);
      expect(tester.takeException(), isNull);
    },
  );
}
