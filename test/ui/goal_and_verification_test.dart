import 'dart:convert';

import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/services/desktop.dart';
import 'package:agy_client/l10n/strings.dart';
import 'package:agy_client/ui/pages/chat_page.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/shell/banners.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/chat_step_card.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _GoalAndVerifyController extends HermeticTestController {
  _GoalAndVerifyController()
    : super(
        backend: FakeNativeBackend(nativeLoaded: false, serverState: 'running'),
      );

  String? _lastError;

  @override
  String? get lastError => _lastError;

  @override
  void clearError() {
    _lastError = null;
    notifyListeners();
  }

  void setActiveChatState({
    required String cascadeId,
    required List<ChatStep> steps,
    List<BackgroundTaskItem> runningTasks = const [],
    List<ActiveGoalItem> activeGoals = const [],
    String? lastError,
  }) {
    conversationState.activeCascadeId = cascadeId;
    conversationState.activeStepsByIndex
      ..clear()
      ..addEntries(steps.map((s) => MapEntry(s.index, s)));
    conversationState.invalidateSteps(split: false);
    conversationState.activeBackgroundTaskSlots = List<BackgroundTaskItem?>.from(
      runningTasks,
    );
    conversationState.activeHasLiveBackgroundTasksUpdate =
        runningTasks.isNotEmpty;
    conversationState.activeGoalSlots = List<ActiveGoalItem?>.from(activeGoals);
    conversationState.activeHasLiveGoalsUpdate = activeGoals.isNotEmpty;
    _lastError = lastError;
    notifyListeners();
  }
}

Widget _wrap(Widget child, {Locale locale = const Locale('en')}) => MaterialApp(
  locale: locale,
  supportedLocales: supportedUiLocales,
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  theme: buildAgyTheme(
    brightness: Brightness.dark,
    seedColor: const Color(kAgyDefaultSeedArgb),
  ),
  home: Scaffold(body: child),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('AccountVerificationInfo parser and allowlist', () {
    test('extracts VALIDATION_REQUIRED from google.rpc.ErrorInfo JSON and validates host allowlists', () {
      const validationUrl =
          'https://accounts.google.com/signin/v2/challenge/verify?flow=1';
      const learnMoreUrl = 'https://support.google.com/accounts/answer/12345';
      final detailsJson = jsonEncode({
        'error': {
          'code': 403,
          'message': 'Account verification required',
          'details': [
            {
              '@type': 'type.googleapis.com/google.rpc.ErrorInfo',
              'reason': 'VALIDATION_REQUIRED',
              'domain': 'cloudcode-pa.googleapis.com',
              'metadata': {
                'validation_url': validationUrl,
                'validation_learn_more_url': learnMoreUrl,
              },
            },
          ],
        },
      });

      final info = parseAccountVerificationRequired(rawDetails: detailsJson);
      expect(info, isNotNull);
      expect(info!.validationUrl, validationUrl);
      expect(info.learnMoreUrl, learnMoreUrl);

      // Untrusted host MUST be rejected.
      final evilJson = detailsJson.replaceAll(
        'accounts.google.com',
        'evil.example.com',
      );
      expect(parseAccountVerificationRequired(rawDetails: evilJson), isNull);

      // Non-HTTPS or path traversal MUST be rejected.
      expect(
        sanitizeVerificationUrl(
          'http://accounts.google.com/verify',
          allowedHosts: kVerificationAllowedHosts,
        ),
        isNull,
      );
      expect(
        sanitizeVerificationUrl(
          'https://accounts.google.com/../evil',
          allowedHosts: kVerificationAllowedHosts,
        ),
        isNull,
      );
    });

    test('ChatStep.fromJson attaches verificationRequired on error steps', () {
      const url = 'https://myaccount.google.com/verify?token=abc';
      final step = ChatStep.fromJson(2, {
        'type': 'CORTEX_STEP_TYPE_ERROR_MESSAGE',
        'status': 'CORTEX_STEP_STATUS_ERROR',
        'errorMessage': {
          'error': {
            'userErrorMessage': 'Please verify your account',
            'details': jsonEncode({
              'error': {
                'message': 'Verification required',
                'details': [
                  {
                    '@type': 'type.googleapis.com/google.rpc.ErrorInfo',
                    'reason': 'VALIDATION_REQUIRED',
                    'metadata': {'validation_url': url},
                  },
                ],
              },
            }),
          },
        },
      });
      expect(step.kind, ChatStepKind.error);
      expect(step.verificationRequired, isNotNull);
      expect(step.verificationRequired!.validationUrl, url);
    });
  });

  group('Complete verification UI (1:1 Antigravity 2.0)', () {
    testWidgets(
      'ChatStepCard renders Verification required with Complete verification button opening external URL',
      (tester) async {
        const validationUrl = 'https://accounts.google.com/verify/account';
        const learnMoreUrl = 'https://support.google.com/accounts/answer/999';
        final opened = <Uri>[];
        debugExternalUriLauncher = (uri) async {
          opened.add(uri);
          return true;
        };
        addTearDown(() => debugExternalUriLauncher = null);

        final step = ChatStep(
          index: 1,
          kind: ChatStepKind.error,
          rawType: 'CORTEX_STEP_TYPE_ERROR_MESSAGE',
          status: 'CORTEX_STEP_STATUS_ERROR',
          title: 'Verification required',
          text: 'Verification required',
          codeOrOutput: 'raw error details',
          verificationRequired: const AccountVerificationInfo(
            validationUrl: validationUrl,
            learnMoreUrl: learnMoreUrl,
          ),
        );

        await tester.pumpWidget(
          _wrap(
            ChatStepCard(
              step: step,
              showThinking: false,
              codeFontSize: 13,
              conversationRunning: false,
            ),
          ),
        );
        await tester.pump();

        expect(find.text('Verification required'), findsOneWidget);
        expect(
          find.text('Please verify your account to continue using Antigravity.'),
          findsOneWidget,
        );
        expect(find.text('Complete verification'), findsOneWidget);
        expect(find.text('Learn more'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('btn_complete_verification')));
        await tester.pump();
        expect(opened, contains(Uri.parse(validationUrl)));

        await tester.tap(find.byKey(const ValueKey('btn_verification_learn_more')));
        await tester.pump();
        expect(opened, contains(Uri.parse(learnMoreUrl)));
      },
    );

    testWidgets(
      'ChatComposer and ShellBanner show Complete verification when RPC error carries VALIDATION_REQUIRED',
      (tester) async {
        const validationUrl = 'https://accounts.google.com/signin/verify';
        final opened = <Uri>[];
        debugExternalUriLauncher = (uri) async {
          opened.add(uri);
          return true;
        };
        addTearDown(() => debugExternalUriLauncher = null);

        final ctrl = _GoalAndVerifyController();
        addTearDown(ctrl.dispose);
        ctrl.setActiveChatState(
          cascadeId: 'verify-conv',
          steps: const [
            ChatStep(
              index: 0,
              kind: ChatStepKind.userInput,
              rawType: 'USER_INPUT',
              status: 'DONE',
              text: 'Hello',
            ),
          ],
          lastError:
              'rpc error (permission_denied): {"error":{"details":[{"@type":"type.googleapis.com/google.rpc.ErrorInfo","reason":"VALIDATION_REQUIRED","metadata":{"validation_url":"$validationUrl"}}]}}',
        );

        tester.view.physicalSize = const Size(1280, 860);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(
          _wrap(
            Column(
              children: [
                ShellBanner(ctrl),
                Expanded(
                  child: ChatPage(
                    controller: ctrl,
                    sidebarCollapsed: false,
                    onToggleSidebar: () {},
                    inspectorOpen: false,
                    inspectorTab: InspectorTab.files,
                    onOpenInspectorTab: (_) {},
                  ),
                ),
              ],
            ),
          ),
        );
        await tester.pump();

        expect(
          find.byKey(const ValueKey('composer_verification_required_card')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('shell_complete_verification_button')),
          findsOneWidget,
        );

        await tester.tap(
          find.descendant(
            of: find.byKey(
              const ValueKey('composer_verification_required_card'),
            ),
            matching: find.byKey(const ValueKey('btn_complete_verification')),
          ),
        );
        await tester.pump();
        expect(opened, contains(Uri.parse(validationUrl)));

        // Dismiss clears the composer verification card cleanly.
        await tester.tap(
          find.descendant(
            of: find.byKey(
              const ValueKey('composer_verification_required_card'),
            ),
            matching: find.byKey(const ValueKey('btn_dismiss_verification')),
          ),
        );
        await tester.pump();
        expect(
          find.byKey(const ValueKey('composer_verification_required_card')),
          findsNothing,
        );
      },
    );
  });

  group('Active goal indicator (1:1 Antigravity 2.0)', () {
    testWidgets(
      'displays combined "1 task running, 1 active goal" inline and opens respective panels',
      (tester) async {
        final ctrl = _GoalAndVerifyController();
        addTearDown(ctrl.dispose);
        ctrl.setActiveChatState(
          cascadeId: 'goal-conv',
          steps: const [
            ChatStep(
              index: 0,
              kind: ChatStepKind.userInput,
              rawType: 'USER_INPUT',
              status: 'DONE',
              text: '/goal finish refactoring',
            ),
            ChatStep(
              index: 1,
              kind: ChatStepKind.plannerResponse,
              rawType: 'PLANNER_RESPONSE',
              status: 'DONE',
              text: 'Working through the first phase.',
            ),
          ],
          runningTasks: const [
            BackgroundTaskItem(
              id: 'task-1',
              label: 'Run tests',
              command: 'flutter test',
              isRunning: true,
            ),
          ],
          activeGoals: const [
            ActiveGoalItem(
              id: 'goal-0',
              title: 'finish refactoring',
              isActive: true,
              stepIndex: 0,
            ),
          ],
        );

        String? openedTaskId;
        InspectorTab? openedTab;
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(
          _wrap(
            ChatPage(
              controller: ctrl,
              sidebarCollapsed: false,
              onToggleSidebar: () {},
              inspectorOpen: false,
              inspectorTab: InspectorTab.files,
              onOpenInspectorTab: (tab) => openedTab = tab,
              onOpenBackgroundTask: (id) => openedTaskId = id,
            ),
          ),
        );
        await tester.pump();

        expect(find.text('1 task running'), findsOneWidget);
        expect(find.text('1 active goal'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('inline_running_tasks_link')));
        await tester.pump();
        expect(openedTaskId, 'task-1');

        await tester.tap(find.byKey(const ValueKey('inline_active_goals_link')));
        await tester.pump();
        expect(openedTab, InspectorTab.overview);
      },
    );

    testWidgets(
      'displays "1 active goal" when /goal is active without running background tasks, and hides after GOAL_COMPLETE',
      (tester) async {
        final ctrl = _GoalAndVerifyController();
        addTearDown(ctrl.dispose);
        ctrl.setActiveChatState(
          cascadeId: 'goal-only',
          steps: const [
            ChatStep(
              index: 0,
              kind: ChatStepKind.userInput,
              rawType: 'USER_INPUT',
              status: 'DONE',
              text: '/goal ship smoothness fixes',
            ),
            ChatStep(
              index: 1,
              kind: ChatStepKind.plannerResponse,
              rawType: 'PLANNER_RESPONSE',
              status: 'DONE',
              text: 'In progress.',
            ),
          ],
        );

        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(
          _wrap(
            ChatPage(
              controller: ctrl,
              sidebarCollapsed: false,
              onToggleSidebar: () {},
              inspectorOpen: false,
              inspectorTab: InspectorTab.files,
              onOpenInspectorTab: (_) {},
            ),
          ),
        );
        await tester.pump();

        expect(find.text('1 active goal'), findsOneWidget);
        expect(find.text('ship smoothness fixes'), findsOneWidget);

        // Once planner emits GOAL_COMPLETE marker, active goal count drops to 0.
        ctrl.setActiveChatState(
          cascadeId: 'goal-only',
          steps: const [
            ChatStep(
              index: 0,
              kind: ChatStepKind.userInput,
              rawType: 'USER_INPUT',
              status: 'DONE',
              text: '/goal ship smoothness fixes',
            ),
            ChatStep(
              index: 1,
              kind: ChatStepKind.plannerResponse,
              rawType: 'PLANNER_RESPONSE',
              status: 'DONE',
              text: 'All done.\n<!-- GOAL_COMPLETE -->',
            ),
          ],
        );
        await tester.pump();
        expect(find.text('1 active goal'), findsNothing);
      },
    );

    test(
      'mentioning /goal mid-sentence or on line 2 does not create an active goal or conclude an earlier real /goal',
      () {
        final ctrl = _GoalAndVerifyController();
        addTearDown(ctrl.dispose);

        // Plain prose mentioning /goal must NOT trigger an active goal.
        ctrl.setActiveChatState(
          cascadeId: 'prose-goal',
          steps: const [
            ChatStep(
              index: 0,
              kind: ChatStepKind.userInput,
              rawType: 'USER_INPUT',
              status: 'DONE',
              text: 'Explain how /goal works',
            ),
            ChatStep(
              index: 1,
              kind: ChatStepKind.userInput,
              rawType: 'USER_INPUT',
              status: 'DONE',
              text: 'Line 1\n/goal on second line',
            ),
          ],
        );
        expect(ctrl.activeGoals, isEmpty);
        expect(ctrl.activeGoalCount, 0);

        // A real leading /goal stays active even when a follow-up mentions /goal in prose.
        ctrl.setActiveChatState(
          cascadeId: 'real-goal-then-prose',
          steps: const [
            ChatStep(
              index: 0,
              kind: ChatStepKind.userInput,
              rawType: 'USER_INPUT',
              status: 'DONE',
              text: '/goal finish release checks',
            ),
            ChatStep(
              index: 1,
              kind: ChatStepKind.userInput,
              rawType: 'USER_INPUT',
              status: 'DONE',
              text: 'Also explain how /goal detects completion',
            ),
          ],
        );
        expect(ctrl.activeGoals, hasLength(1));
        expect(ctrl.activeGoals.single.title, 'finish release checks');
        expect(ctrl.activeGoals.single.isActive, isTrue);
        expect(ctrl.activeGoalCount, 1);
      },
    );
  });
}
