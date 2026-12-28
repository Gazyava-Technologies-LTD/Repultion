import 'dart:io';

import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/services/notifications.dart';
import 'package:agy_client/l10n/messages.dart';
import 'package:agy_client/ui/pages/chat_page.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

void main() {
  group('Antigravity 2.0 notification formatting', () {
    test('formats agent finished with and without conversation title', () {
      final withTitle = formatAgentFinishedNotification(
        'UI Development Debt Tracker',
      );
      expect(withTitle.title, 'Repultion');
      expect(
        translate('en', withTitle.body, withTitle.bodyArgs),
        'Agent finished: UI Development Debt Tracker',
      );
      expect(
        translate('ru', withTitle.body, withTitle.bodyArgs),
        'Агент завершил: UI Development Debt Tracker',
      );

      final untitled = formatAgentFinishedNotification('New Conversation');
      expect(untitled.body, 'Agent finished');
      expect(untitled.bodyArgs, isEmpty);
      expect(translate('ru', untitled.body), 'Агент завершил работу');
    });

    test('sanitizes ANSI escapes, control chars, newlines, and truncates safely', () {
      expect(
        sanitizeNotificationText('echo \x1b[31mhello\x1b[0m\n\tworld'),
        'echo hello world',
      );
      final long = 'a' * 250;
      final truncated = sanitizeNotificationText(long, maxLength: 20);
      expect(truncated, '${'a' * 20}…');
    });

    test('formats terminal, URL, site, download, askQuestion, workflow, and sensitive permissions', () {
      final cmd = formatWaitingStepNotification({
        'type': 'CORTEX_STEP_TYPE_RUN_COMMAND',
        'runCommand': {'commandLine': 'flutter test --no-pub'},
      });
      expect(cmd.title, 'Requesting your permission in Terminal:');
      expect(
        translate('en', cmd.body, cmd.bodyArgs),
        'Command: flutter test --no-pub',
      );
      expect(
        translate('ru', cmd.title),
        'Требуется ваше разрешение в терминале:',
      );

      final openUrl = formatWaitingStepNotification({
        'type': 'CORTEX_STEP_TYPE_OPEN_BROWSER_URL',
        'openBrowserUrl': {'url': 'https://antigravity.google/docs'},
      });
      expect(openUrl.title, 'Requesting your permission to open URL:');
      expect(
        translate('en', openUrl.body, openUrl.bodyArgs),
        'URL: https://antigravity.google/docs',
      );

      final site = formatWaitingStepNotification({
        'requestedInteraction': {
          'permission': {
            'resource': {
              'action': 'execute_url',
              'target': 'https://example.com',
            },
          },
        },
      });
      expect(site.title, 'Requesting your permission to open site:');
      expect(site.body, 'https://example.com');

      final dl = formatWaitingStepNotification({
        'requestedInteraction': {
          'permission': {
            'resource': {
              'action': 'download_url',
              'target': 'https://example.com/file.zip',
            },
          },
        },
      });
      expect(dl.title, 'Requesting your permission to download from:');
      expect(dl.body, 'https://example.com/file.zip');

      final singleQ = formatWaitingStepNotification({
        'type': 'CORTEX_STEP_TYPE_ASK_QUESTION',
        'askQuestion': {
          'questions': [
            {'question': 'Which database driver?'},
          ],
        },
      });
      expect(singleQ.title, 'The agent has a question for you:');
      expect(singleQ.body, 'Which database driver?');

      final multiQ = formatWaitingStepNotification({
        'type': 'CORTEX_STEP_TYPE_ASK_QUESTION',
        'askQuestion': {
          'questions': [{}, {}],
        },
      });
      expect(multiQ.title, 'The agent has questions for you:');
      expect(multiQ.body, 'Click to respond to the questions.');

      final wf = formatWaitingStepNotification({
        'requestedInteraction': {
          'permission': {
            'workflowCall': {
              'workflowDescription': 'Nightly build',
              'toolName': 'run_command',
            },
            'resource': {'target': 'deploy.sh'},
          },
        },
      });
      expect(
        translate('en', wf.title, wf.titleArgs),
        'Workflow permission (Nightly build):',
      );
      expect(
        translate('en', wf.body, wf.bodyArgs),
        'run_command: deploy.sh',
      );

      final sensitive = formatWaitingStepNotification({
        'requestedInteraction': {
          'permission': {'sensitiveAction': true},
        },
      });
      expect(sensitive.title, 'Confirm sensitive action');
      expect(
        sensitive.body,
        'Open to review and confirm before the agent continues.',
      );
    });

    testWidgets('background summary waitingSteps sends specific OS notification once', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      const channel = MethodChannel('agy_client/tray');
      final trayCalls = <MethodCall>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        (call) async {
          trayCalls.add(call);
          return null;
        },
      );
      addTearDown(() {
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        );
        debugDefaultTargetPlatformOverride = null;
      });

      final backend = FakeNativeBackend(
        nativeLoaded: false,
        serverState: 'running',
        supportsEventWakeup: true,
        initialSettings: const ClientSettings(
          autoStartServer: false,
          notifyPermissionPrompt: true,
          notifyTaskComplete: true,
        ),
      );
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      // Seed initial summary stream so subsequent updates are treated as live.
      backend.enqueueEvent(
        const CoreEvent(
          type: 'streamMessage',
          raw: {
            'streamId': 'summaries_local',
            'payload': {'updates': <String, dynamic>{}},
          },
        ),
      );
      await tester.pump(const Duration(milliseconds: 50));

      // Background conversation enters waiting state with a Terminal command.
      final waitingPayload = {
        'streamId': 'summaries_local',
        'payload': {
          'updates': {
            'bg-conv': {
              'summary': 'UI Development Debt Tracker',
              'status': 'CASCADE_RUN_STATUS_WAITING',
              'notFullyIdle': true,
              'stepCount': 4,
              'waitingSteps': [
                {
                  'stepIndex': 3,
                  'step': {
                    'type': 'CORTEX_STEP_TYPE_RUN_COMMAND',
                    'runCommand': {'commandLine': 'git status'},
                  },
                },
              ],
            },
          },
        },
      };
      backend.enqueueEvent(CoreEvent(type: 'streamMessage', raw: waitingPayload));
      await tester.pump(const Duration(milliseconds: 50));
      // Duplicate update for the same step must not send a second notification.
      backend.enqueueEvent(CoreEvent(type: 'streamMessage', raw: waitingPayload));
      await tester.pump(const Duration(milliseconds: 50));

      final permNotifs = trayCalls
          .where((c) => c.method == 'showNotification')
          .toList();
      expect(permNotifs, hasLength(1));
      expect(permNotifs.single.arguments, {
        'title': 'Requesting your permission in Terminal:',
        'body': 'Command: git status',
        'silent': true,
      });

      // Background conversation finishes -> sends "Agent finished: <title>".
      trayCalls.clear();
      backend.enqueueEvent(
        const CoreEvent(
          type: 'streamMessage',
          raw: {
            'streamId': 'summaries_local',
            'payload': {
              'updates': {
                'bg-conv': {
                  'summary': 'UI Development Debt Tracker',
                  'status': 'CASCADE_RUN_STATUS_IDLE',
                  'notFullyIdle': false,
                  'stepCount': 5,
                },
              },
            },
          },
        ),
      );
      await tester.pump(const Duration(milliseconds: 50));

      final doneNotifs = trayCalls
          .where((c) => c.method == 'showNotification')
          .toList();
      expect(doneNotifs, hasLength(1));
      expect(doneNotifs.single.arguments, {
        'title': 'Repultion',
        'body': 'Agent finished: UI Development Debt Tracker',
        'silent': true,
      });
    });
  });

  group('Antigravity 2.0 dynamic home greeting', () {
    test('cycles through all 3 greetings in EN and RU with first name', () {
      expect(
        formatHomeGreeting(language: 'en', userName: 'Авкярко Иванов', index: 0),
        "Good to see you, Авкярко. What's next?",
      );
      expect(
        formatHomeGreeting(language: 'en', userName: 'Авкярко Иванов', index: 1),
        'Welcome back, Авкярко. Where should we pick up?',
      );
      expect(
        formatHomeGreeting(language: 'en', userName: 'Авкярко Иванов', index: 2),
        'Hey Авкярко, what should we build today?',
      );
      expect(
        formatHomeGreeting(language: 'en', userName: 'Авкярко Иванов', index: 3),
        "Good to see you, Авкярко. What's next?",
      );
      expect(
        formatHomeGreeting(language: 'ru', userName: 'Авкярко', index: 1),
        'С возвращением, Авкярко. С чего продолжим?',
      );
      expect(
        formatHomeGreeting(language: 'ru', userName: '', index: 2),
        'Здравствуйте. Что создадим сегодня?',
      );
    });

    test('persists homeGreetingNext across restarts via ui_preferences.json', () async {
      final tmp = Directory.systemTemp.createTempSync('agy-greeting-prefs-');
      addTearDown(() => tmp.deleteSync(recursive: true));

      final ctrl1 = HermeticTestController(
        backend: FakeNativeBackend(
          nativeLoaded: false,
          serverState: 'stopped',
          initialSettings: const ClientSettings(autoStartServer: false),
        ),
      );
      await ctrl1.initialize(dataDir: tmp.path);
      expect(ctrl1.consumeHomeGreetingIndex(), 0);
      await ctrl1.prepareForExit();
      ctrl1.dispose();

      final ctrl2 = HermeticTestController(
        backend: FakeNativeBackend(
          nativeLoaded: false,
          serverState: 'stopped',
          initialSettings: const ClientSettings(autoStartServer: false),
        ),
      );
      addTearDown(ctrl2.dispose);
      await ctrl2.initialize(dataDir: tmp.path);
      expect(ctrl2.consumeHomeGreetingIndex(), 1);
      expect(ctrl2.consumeHomeGreetingIndex(), 2);
      expect(ctrl2.consumeHomeGreetingIndex(), 0);
      await ctrl2.prepareForExit();
    });

    testWidgets('ChatPage rotates greeting on each new empty draft', (
      tester,
    ) async {
      final backend = FakeNativeBackend(
        nativeLoaded: false,
        serverState: 'running',
        supportsEventWakeup: true,
        initialSettings: const ClientSettings(autoStartServer: false),
      );
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);
      await ctrl.initialize();

      await tester.pumpWidget(
        MaterialApp(
          theme: buildAgyTheme(
            brightness: Brightness.dark,
            seedColor: const Color(kAgyDefaultSeedArgb),
          ),
          home: Scaffold(
            body: SizedBox(
              width: 900,
              height: 700,
              child: ChatPage(
                controller: ctrl,
                inspectorOpen: false,
                inspectorTab: InspectorTab.overview,
                onOpenInspectorTab: (_) {},
                sidebarCollapsed: false,
                onToggleSidebar: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text("Good to see you. What's next?"), findsOneWidget);

      // Starting a new draft rotates to greeting #1.
      ctrl.startNewDraft();
      await tester.pumpAndSettle();
      expect(find.text('Welcome back. Where should we pick up?'), findsOneWidget);

      // Starting another new draft rotates to greeting #2.
      ctrl.startNewDraft();
      await tester.pumpAndSettle();
      expect(
        find.text('Hey there, what should we build today?'),
        findsOneWidget,
      );
    });
  });
}
