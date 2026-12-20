import 'package:flutter_test/flutter_test.dart';
import 'package:agy_client/core/models.dart';

void main() {
  test('restoring quota drops only windows whose reset has passed', () {
    final reset = DateTime.utc(2026, 6, 1, 12);
    final snapshot = AccountQuotaSnapshot.fromJson({
      'groups': [
        {
          'displayName': 'Gemini',
          'buckets': [
            {'window': '5h', 'remainingFraction': 0, 'resetTime': reset.toIso8601String()},
            {'window': 'weekly', 'remainingFraction': 0.6},
          ],
        },
      ],
    });

    final group = snapshot.currentGroups(reset).single;
    expect(group.displayName, 'Gemini');
    expect(group.buckets.single.window, 'weekly');
    expect(snapshot.groups.single.buckets, hasLength(2));
  });

  test('quota reset labels distinguish the last minute from a past reset', () {
    String label(int seconds) => QuotaBucketInfo(
      bucketId: 'limit',
      window: '5h',
      displayName: '5h',
      remainingFraction: 0,
      resetTime: DateTime.now().add(Duration(seconds: seconds)),
    ).resetRelativeLabel;

    expect(label(30), 'Resets in <1m');
    expect(label(90), 'Resets in 1m');
    expect(label(-30), 'Resets soon');
  });

  group('ServerStatus matrix', () {
    for (final state in ['stopped', 'starting', 'running', 'error', 'unknown']) {
      test('flags for state=$state', () {
        final s = ServerStatus.fromJson({
          'state': state,
          'port': state == 'running' ? 7671 : 0,
          'pid': state == 'running' ? 1234 : null,
          'binaryPath': 'C:\\ls.exe',
          'baseUrl': 'https://127.0.0.1:7671',
          'lastError': state == 'error' ? 'boom' : null,
        });
        expect(s.isRunning, state == 'running');
        expect(s.isStarting, state == 'starting');
        expect(s.port, state == 'running' ? 7671 : 0);
      });
    }
  });

  group('ClientSettings serialization and copyWith matrix', () {
    test('defaults on empty JSON', () {
      final s = ClientSettings.fromJson(const {});
      expect(s.languageServerPath, isNull);
      expect(s.managedBackendsDir, isNull);
      expect(s.themeMode, 'system');
      expect(s.useDynamicColor, isTrue);
      expect(s.autoStartServer, isTrue);
      expect(s.killOnExitJob, isTrue);
      expect(s.executionMode, 'local');
    });

    test('round-trips every toggle and path combination', () {
      for (final customize in [false, true]) {
        for (final kill in [false, true]) {
          for (final mode in ['local', 'cloud']) {
            for (final theme in ['system', 'light', 'dark']) {
              final orig = ClientSettings(
                languageServerPath: customize ? r'D:\bin\language_server.exe' : null,
                managedBackendsDir: kill ? r'D:\backends' : null,
                themeMode: theme,
                seedColorArgb: 0xFF336699,
                useDynamicColor: !customize,
                codeFontSize: 15.5,
                showThinking: !kill,
                showToolSteps: customize,
                autoStartServer: kill,
                activeAccountId: 'acc_1',
                interfaceLayout: 'compact',
                queuedMessageDelivery: 'interrupt',
                sendKeyMode: 'ctrl_enter',
                preventSleep: customize,
                notifyTaskComplete: kill,
                notifyPermissionPrompt: !customize,
                notifySound: customize,
                executionMode: mode,
                killOnExitJob: kill,
              );
              final decoded = ClientSettings.fromJson(orig.toJson());
              expect(decoded.languageServerPath, orig.languageServerPath);
              expect(decoded.managedBackendsDir, orig.managedBackendsDir);
              expect(decoded.themeMode, orig.themeMode);
              expect(decoded.seedColorArgb, orig.seedColorArgb);
              expect(decoded.useDynamicColor, orig.useDynamicColor);
              expect(decoded.codeFontSize, orig.codeFontSize);
              expect(decoded.showThinking, orig.showThinking);
              expect(decoded.showToolSteps, orig.showToolSteps);
              expect(decoded.autoStartServer, orig.autoStartServer);
              expect(decoded.activeAccountId, orig.activeAccountId);
              expect(decoded.interfaceLayout, orig.interfaceLayout);
              expect(decoded.queuedMessageDelivery, orig.queuedMessageDelivery);
              expect(decoded.sendKeyMode, orig.sendKeyMode);
              expect(decoded.preventSleep, orig.preventSleep);
              expect(decoded.notifyTaskComplete, orig.notifyTaskComplete);
              expect(decoded.notifyPermissionPrompt, orig.notifyPermissionPrompt);
              expect(decoded.notifySound, orig.notifySound);
              expect(decoded.executionMode, orig.executionMode);
              expect(decoded.killOnExitJob, orig.killOnExitJob);
            }
          }
        }
      }
    });

    test('copyWith clear flags override non-null paths', () {
      const base = ClientSettings(
        languageServerPath: r'D:\a\language_server.exe',
        managedBackendsDir: r'D:\backends',
      );
      final cleared = base.copyWith(
        clearLanguageServerPath: true,
        clearManagedBackendsDir: true,
      );
      expect(cleared.languageServerPath, isNull);
      expect(cleared.managedBackendsDir, isNull);
    });
  });

  group('BackendUpdateStatus matrix', () {
    final cases = [
      (
        checked: false,
        hasError: false,
        updateAvailable: false,
        current: '',
        latest: '2.41.1',
        expectedUpToDate: false,
      ),
      (
        checked: true,
        hasError: true,
        updateAvailable: false,
        current: '2.41.1',
        latest: '2.41.1',
        expectedUpToDate: false,
      ),
      (
        checked: true,
        hasError: false,
        updateAvailable: false,
        current: '',
        latest: '2.41.1',
        expectedUpToDate: false,
      ),
      (
        checked: true,
        hasError: false,
        updateAvailable: true,
        current: '2.39.0',
        latest: '2.41.1',
        expectedUpToDate: false,
      ),
      (
        checked: true,
        hasError: false,
        updateAvailable: false,
        current: '2.41.1',
        latest: '2.41.1',
        expectedUpToDate: true,
      ),
    ];

    for (final c in cases) {
      test(
        'isUpToDate=${c.expectedUpToDate} for checked=${c.checked} err=${c.hasError} avail=${c.updateAvailable} cur=${c.current}',
        () {
          final st = BackendUpdateStatus(
            checked: c.checked,
            hasError: c.hasError,
            updateAvailable: c.updateAvailable,
            currentVersion: c.current,
            latestVersion: c.latest,
          );
          expect(st.isUpToDate, c.expectedUpToDate);
        },
      );
    }

    test('fromJson with empty map never marks checked=true', () {
      final st = BackendUpdateStatus.fromJson(const {});
      expect(st.checked, isFalse);
      expect(st.isUpToDate, isFalse);
    });

    test('releaseByVersion and installedByVersion match regardless of v-prefix', () {
      const st = BackendUpdateStatus(
        releases: [
          HubReleaseInfo(version: '2.41.1', date: '2026-12-15'),
          HubReleaseInfo(version: '2.39.0', date: '2026-12-08'),
        ],
        installedBackends: [
          InstalledBackendVersion(
            version: '2.41.1',
            binaryPath: r'C:\b\2.41.1\language_server.exe',
            source: 'managed',
          ),
        ],
      );
      expect(st.releaseByVersion('2.41.1')?.date, '2026-12-15');
      expect(st.releaseByVersion('2.39.0')?.date, '2026-12-08');
      expect(st.releaseByVersion('9.9.9'), isNull);
      expect(st.installedByVersion('2.41.1')?.source, 'managed');
      expect(st.installedByVersion('2.39.0'), isNull);
    });
  });

  group('ChatStep parsing matrix', () {
    final stepCases = <({String type, Map<String, dynamic> payload, ChatStepKind kind, String expectedText})>[
      (
        type: 'CORTEX_STEP_TYPE_USER_INPUT',
        payload: {
          'userInput': {
            'items': [
              {'text': 'First'},
              {'text': 'Second'},
            ],
          },
        },
        kind: ChatStepKind.userInput,
        expectedText: 'FirstSecond',
      ),
      (
        type: 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
        payload: {
          'plannerResponse': {
            'modifiedResponse': 'Answer text',
            'thought': 'Thinking...',
          },
        },
        kind: ChatStepKind.plannerResponse,
        expectedText: 'Answer text',
      ),
      (
        type: 'CORTEX_STEP_TYPE_RUN_COMMAND',
        payload: {
          'runCommand': {
            'commandLine': 'flutter test',
            'exitCode': 0,
            'stdout': 'passed',
          },
        },
        kind: ChatStepKind.runCommand,
        expectedText: 'flutter test',
      ),
      (
        type: 'CORTEX_STEP_TYPE_ERROR_MESSAGE',
        payload: {
          'errorMessage': {
            'error': {'userErrorMessage': 'Rate limited'},
          },
        },
        kind: ChatStepKind.error,
        expectedText: 'Rate limited',
      ),
      (
        type: 'CORTEX_STEP_TYPE_VIEW_FILE',
        payload: {
          'viewFile': {'absolutePathUri': 'file:///d:/test.dart'},
        },
        kind: ChatStepKind.viewFile,
        expectedText: 'test.dart',
      ),
      (
        type: 'CORTEX_STEP_TYPE_GREP_SEARCH',
        payload: {
          'grepSearch': {'query': 'workspacePath'},
        },
        kind: ChatStepKind.search,
        expectedText: 'workspacePath',
      ),
      (
        type: 'CORTEX_STEP_TYPE_CODE_ACTION',
        payload: {
          'codeAction': {
            'actionSpec': {
              'createFile': {'path': {'absoluteUri': 'file:///d:/new.dart'}},
            },
          },
        },
        kind: ChatStepKind.codeAction,
        expectedText: 'new.dart',
      ),
    ];

    for (final c in stepCases) {
      test('parses ${c.type}', () {
        final step = ChatStep.fromJson(0, {
          'type': c.type,
          'status': 'CORTEX_STEP_STATUS_DONE',
          ...c.payload,
        });
        expect(step.kind, c.kind);
        expect(step.text, c.expectedText);
      });
    }
  });

  group('AccountProfile and ConversationSummary matrix', () {
    test('AccountProfile round-trip preserves all fields', () {
      const p = AccountProfile(
        id: 'prof_1',
        appDataDir: 'antigravity',
        email: 'user@example.com',
        userName: 'Tester',
        planName: 'Pro',
        isPro: true,
        label: 'Work',
        isolated: true,
      );
      final decoded = AccountProfile.fromJson(p.toJson());
      expect(decoded.id, p.id);
      expect(decoded.email, p.email);
      expect(decoded.userName, p.userName);
      expect(decoded.planName, p.planName);
      expect(decoded.isPro, isTrue);
      expect(decoded.label, 'Work');
      expect(decoded.isolated, isTrue);
    });

    test('ConversationSummary detects cloud flag and timestamps', () {
      final sum = ConversationSummary(
        cascadeId: 'c1',
        trajectoryId: 't1',
        title: 'Fix bug',
        stepCount: 12,
        status: 'CASCADE_RUN_STATUS_IDLE',
        isCloud: true,
        workspaceUris: const ['file:///d:/repo'],
        lastModifiedTime: DateTime.utc(2026, 12, 15, 10),
      );
      expect(sum.cascadeId, 'c1');
      expect(sum.title, 'Fix bug');
      expect(sum.stepCount, 12);
      expect(sum.isCloud, isTrue);
      expect(sum.workspaceUris, ['file:///d:/repo']);
      expect(sum.lastModifiedTime, isNotNull);
    });
  });
}
