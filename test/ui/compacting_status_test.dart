import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/l10n/strings.dart';
import 'package:agy_client/ui/pages/chat/input.dart';
import 'package:agy_client/ui/widgets/composer_status_text.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _CompactingTestController extends HermeticTestController {
  _CompactingTestController({required super.backend});

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    if (method == 'GetAuthStatus') {
      return {
        'authResult': {'hasValidAuth': true},
      };
    }
    if (method == 'GetCascadeModelConfigData') {
      return {'clientModelConfigs': const <dynamic>[]};
    }
    if (method == 'GetCascadeTrajectorySteps') {
      return {'steps': const <dynamic>[]};
    }
    return const {};
  }
}

void _emitStream(
  FakeNativeBackend backend,
  String streamId,
  Map<String, dynamic> payload,
) {
  backend.enqueueEvent(
    CoreEvent(
      type: 'streamMessage',
      raw: {'streamId': streamId, 'payload': payload},
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('ActiveHookStatus and checkpoint detection', () {
    test('parses camelCase, snake_case, ISO and proto timestamp formats', () {
      final camel = ActiveHookStatus.fromJson({
        'hookName': 'context_summary',
        'hookType': 'HOOK_TYPE_PRE_INVOCATION',
        'startedAt': '2026-12-30T20:00:00Z',
      });
      expect(camel, isNotNull);
      expect(camel!.isCompacting, isTrue);
      expect(camel.hookType, 'HOOK_TYPE_PRE_INVOCATION');
      expect(camel.startedAt, DateTime.utc(2026, 12, 30, 20, 0, 0));

      final snake = ActiveHookStatus.fromJson({
        'hook_name': 'context_summary',
        'started_at': {'seconds': '1798660800', 'nanos': 0},
      });
      expect(snake, isNotNull);
      expect(snake!.isCompacting, isTrue);
      expect(
        snake.startedAt,
        DateTime.fromMillisecondsSinceEpoch(1798660800 * 1000, isUtc: true),
      );

      final other = ActiveHookStatus.fromJson({'hookName': 'other_hook'});
      expect(other, isNotNull);
      expect(other!.isCompacting, isFalse);

      expect(ActiveHookStatus.fromJson(null), isNull);
      expect(ActiveHookStatus.fromJson({'hookName': ''}), isNull);
    });

    test('formatCompactingElapsed matches Antigravity 2.0 Tsd formatting', () {
      expect(formatCompactingElapsed(Duration.zero), '0s');
      expect(formatCompactingElapsed(const Duration(seconds: 35)), '35s');
      expect(formatCompactingElapsed(const Duration(seconds: 59)), '59s');
      expect(formatCompactingElapsed(const Duration(seconds: 60)), '1m 0s');
      expect(formatCompactingElapsed(const Duration(seconds: 65)), '1m 5s');
      expect(formatCompactingElapsed(const Duration(seconds: 125)), '2m 5s');
    });

    test('ChatStep identifies active checkpoint compaction steps', () {
      for (final status in const [
        'CORTEX_STEP_STATUS_RUNNING',
        'CORTEX_STEP_STATUS_PENDING',
        'CORTEX_STEP_STATUS_GENERATING',
        'CORTEX_STEP_STATUS_WAITING',
      ]) {
        final step = ChatStep.fromJson(1, {
          'type': 'CORTEX_STEP_TYPE_CHECKPOINT',
          'status': status,
          'checkpoint': const <String, dynamic>{},
        });
        expect(step.isCheckpointStep, isTrue);
        expect(step.isActiveCheckpointStep, isTrue, reason: status);
      }

      final done = ChatStep.fromJson(1, {
        'type': 'CORTEX_STEP_TYPE_CHECKPOINT',
        'status': 'CORTEX_STEP_STATUS_DONE',
        'checkpoint': {'summary': 'Compacted'},
      });
      expect(done.isCheckpointStep, isTrue);
      expect(done.isActiveCheckpointStep, isFalse);

      final normal = ChatStep.fromJson(1, {
        'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
        'status': 'CORTEX_STEP_STATUS_RUNNING',
      });
      expect(normal.isCheckpointStep, isFalse);
      expect(normal.isActiveCheckpointStep, isFalse);
    });
  });

  group('Trajectory stream compacting state', () {
    test('updates and clears activeHook and checkpoint compacting on stream', () async {
      final backend = FakeNativeBackend(
        nativeLoaded: false,
        serverState: 'running',
      );
      final ctrl = _CompactingTestController(backend: backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      await ctrl.selectConversation('conv-1');

      _emitStream(backend, 'agent_state', {
        'update': {
          'conversationId': 'conv-1',
          'status': 'CASCADE_RUN_STATUS_RUNNING',
          'fullyIdle': false,
          'activeHook': {
            'hookName': 'context_summary',
            'startedAt': '2026-12-30T20:00:00Z',
          },
        },
      });
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(ctrl.activeHook?.isCompacting, isTrue);
      expect(ctrl.activeIsCompacting, isTrue);

      // Next update clears activeHook and starts a running CHECKPOINT step.
      _emitStream(backend, 'agent_state', {
        'update': {
          'conversationId': 'conv-1',
          'status': 'CASCADE_RUN_STATUS_RUNNING',
          'fullyIdle': false,
          'mainTrajectoryUpdate': {
            'stepsUpdate': {
              'indices': [0, 1],
              'steps': [
                {
                  'type': 'CORTEX_STEP_TYPE_USER_INPUT',
                  'status': 'CORTEX_STEP_STATUS_DONE',
                  'userInput': {'userResponse': 'Continue'},
                },
                {
                  'type': 'CORTEX_STEP_TYPE_CHECKPOINT',
                  'status': 'CORTEX_STEP_STATUS_RUNNING',
                  'checkpoint': const <String, dynamic>{},
                },
              ],
            },
          },
        },
      });
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(ctrl.activeHook, isNull);
      expect(ctrl.activeIsCheckpointCompacting, isTrue);
      expect(ctrl.activeIsCompacting, isTrue);

      // Checkpoint completes -> no longer compacting.
      _emitStream(backend, 'agent_state', {
        'update': {
          'conversationId': 'conv-1',
          'status': 'CASCADE_RUN_STATUS_RUNNING',
          'fullyIdle': false,
          'mainTrajectoryUpdate': {
            'stepsUpdate': {
              'indices': [1],
              'steps': [
                {
                  'type': 'CORTEX_STEP_TYPE_CHECKPOINT',
                  'status': 'CORTEX_STEP_STATUS_DONE',
                  'checkpoint': {'summary': 'Summary'},
                },
              ],
            },
          },
        },
      });
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(ctrl.activeIsCheckpointCompacting, isFalse);
      expect(ctrl.activeIsCompacting, isFalse);

      // Active hook is cleared when switching conversations.
      _emitStream(backend, 'agent_state', {
        'update': {
          'conversationId': 'conv-1',
          'status': 'CASCADE_RUN_STATUS_RUNNING',
          'fullyIdle': false,
          'activeHook': {'hookName': 'context_summary'},
        },
      });
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(ctrl.activeIsCompacting, isTrue);

      await ctrl.selectConversation('conv-2');
      expect(ctrl.activeHook, isNull);
      expect(ctrl.activeIsCompacting, isFalse);
    });

    test('tracks splitActiveHook and split checkpoint compacting', () async {
      final backend = FakeNativeBackend(
        nativeLoaded: false,
        serverState: 'running',
      );
      final ctrl = _CompactingTestController(backend: backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      await ctrl.openSplitConversation('split-1');

      _emitStream(backend, 'agent_state_split', {
        'update': {
          'conversationId': 'split-1',
          'status': 'CASCADE_RUN_STATUS_RUNNING',
          'fullyIdle': false,
          'activeHook': {'hookName': 'context_summary'},
        },
      });
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(ctrl.splitActiveHook?.isCompacting, isTrue);
      expect(ctrl.splitIsCompacting, isTrue);

      ctrl.closeSplitConversation();
      expect(ctrl.splitActiveHook, isNull);
      expect(ctrl.splitIsCompacting, isFalse);
    });
  });

  group('ComposerStatusText and ChatComposer UI', () {
    Widget wrap(Widget child, {Locale locale = const Locale('en')}) =>
        MaterialApp(
          locale: locale,
          supportedLocales: supportedUiLocales,
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          home: Scaffold(body: Center(child: child)),
        );

    testWidgets('shows Compacting after 5s and elapsed after 30s for activeHook', (
      tester,
    ) async {
      final started = DateTime.utc(2026, 12, 30, 20, 0, 0);
      var now = started.add(const Duration(seconds: 2));
      final hook = ActiveHookStatus(
        hookName: 'context_summary',
        startedAt: started,
      );

      await tester.pumpWidget(
        wrap(
          ComposerStatusText(
            fallbackText: 'Working…',
            activeHook: hook,
            clock: () => now,
          ),
        ),
      );
      expect(find.text('Working…'), findsOneWidget);

      // Advance fake clock past 5s; periodic 1s timer triggers rebuild.
      now = started.add(const Duration(seconds: 6));
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('Compacting'), findsOneWidget);

      // Advance past 30s -> shows elapsed duration.
      now = started.add(const Duration(seconds: 35));
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Compacting · 35s'), findsOneWidget);

      // Advance past 60s -> shows minutes + seconds.
      now = started.add(const Duration(seconds: 65));
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Compacting · 1m 5s'), findsOneWidget);
    });

    testWidgets(
      'checkpoint step shows Compacting immediately and respects executionStatus priority',
      (tester) async {
        await tester.pumpWidget(
          wrap(
            const ComposerStatusText(
              fallbackText: 'Working…',
              isCheckpointCompacting: true,
            ),
          ),
        );
        expect(find.text('Compacting'), findsOneWidget);

        await tester.pumpWidget(
          wrap(
            const ComposerStatusText(
              fallbackText: 'Working…',
              executionStatus: 'Resuming…',
              isCheckpointCompacting: true,
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 250));
        expect(find.text('Resuming…'), findsOneWidget);
      },
    );

    testWidgets('localizes Compacting in RU and LV', (tester) async {
      final started = DateTime.utc(2026, 12, 30, 20, 0, 0);
      final hook = ActiveHookStatus(
        hookName: 'context_summary',
        startedAt: started,
      );

      await tester.pumpWidget(
        wrap(
          ComposerStatusText(
            fallbackText: 'Работает…',
            activeHook: hook,
            clock: () => started.add(const Duration(seconds: 45)),
          ),
          locale: const Locale('ru'),
        ),
      );
      expect(find.text('Сжатие контекста · 45s'), findsOneWidget);

      await tester.pumpWidget(
        wrap(
          ComposerStatusText(
            fallbackText: 'Notiek darbs…',
            activeHook: hook,
            clock: () => started.add(const Duration(seconds: 45)),
          ),
          locale: const Locale('lv'),
        ),
      );
      expect(find.text('Konteksta saspiešana · 45s'), findsOneWidget);
    });

    testWidgets(
      'ChatComposer switches Working… to Compacting when checkpoint runs',
      (tester) async {
        final backend = FakeNativeBackend(
          nativeLoaded: false,
          serverState: 'running',
        );
        final ctrl = _CompactingTestController(backend: backend);
        addTearDown(ctrl.dispose);
        await ctrl.initialize();
        await ctrl.selectConversation('conv-ui');

        await tester.pumpWidget(
          wrap(
            ListenableBuilder(
              listenable: ctrl.mainConversationChanges,
              builder: (context, _) => ChatComposer(
                controller: ctrl,
                isEmptyDraft: false,
                onOpenPlugins: () {},
                onSend: (_, _) async {},
              ),
            ),
          ),
        );

        // Turn is running normally -> shows Working…
        _emitStream(backend, 'agent_state', {
          'update': {
            'conversationId': 'conv-ui',
            'status': 'CASCADE_RUN_STATUS_RUNNING',
            'fullyIdle': false,
          },
        });
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text('Working…'), findsOneWidget);

        // Automatic compaction starts (running CHECKPOINT step) -> switches to Compacting.
        _emitStream(backend, 'agent_state', {
          'update': {
            'conversationId': 'conv-ui',
            'status': 'CASCADE_RUN_STATUS_RUNNING',
            'fullyIdle': false,
            'mainTrajectoryUpdate': {
              'stepsUpdate': {
                'indices': [0],
                'steps': [
                  {
                    'type': 'CORTEX_STEP_TYPE_CHECKPOINT',
                    'status': 'CORTEX_STEP_STATUS_RUNNING',
                    'checkpoint': const <String, dynamic>{},
                  },
                ],
              },
            },
          },
        });
        await tester.pump(const Duration(milliseconds: 100));
        await tester.pump(const Duration(milliseconds: 250));
        expect(find.text('Compacting'), findsOneWidget);
        expect(find.text('Working…'), findsNothing);

        // Checkpoint finishes -> returns to Working…
        _emitStream(backend, 'agent_state', {
          'update': {
            'conversationId': 'conv-ui',
            'status': 'CASCADE_RUN_STATUS_RUNNING',
            'fullyIdle': false,
            'mainTrajectoryUpdate': {
              'stepsUpdate': {
                'indices': [0],
                'steps': [
                  {
                    'type': 'CORTEX_STEP_TYPE_CHECKPOINT',
                    'status': 'CORTEX_STEP_STATUS_DONE',
                    'checkpoint': {'summary': 'Done'},
                  },
                ],
              },
            },
          },
        });
        await tester.pump(const Duration(milliseconds: 100));
        await tester.pump(const Duration(milliseconds: 250));
        expect(find.text('Working…'), findsOneWidget);
        expect(find.text('Compacting'), findsNothing);
      },
    );
  });
}
