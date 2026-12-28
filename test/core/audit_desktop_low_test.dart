import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/controllers/settings.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/services/desktop.dart';
import 'package:agy_client/core/session.dart';
import 'package:agy_client/main.dart' show AgyClientApp;
import 'package:agy_client/ui/pages/inspector/previews.dart';
import 'package:agy_client/ui/pages/settings/application.dart';
import 'package:agy_client/ui/pages/settings_page.dart';
import 'package:agy_client/ui/shell/layout.dart' show openFolderLabel;
import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _DesktopAuditBackend extends FakeNativeBackend {
  _DesktopAuditBackend({
    super.serverState = 'stopped',
  }) : super(
         nativeLoaded: false,
         supportsEventWakeup: true,
         initialSettings: const ClientSettings(autoStartServer: false),
       );

  int shutdownCalls = 0;
  final List<({String kind, double volume})> playedSounds = [];

  @override
  bool playNotificationSound(String kind, {double volume = 1.0}) {
    playedSounds.add((kind: kind, volume: volume));
    return true;
  }

  @override
  void shutdown() {
    shutdownCalls++;
  }

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    enqueueEvent(
      CoreEvent(
        type: 'rpcResult',
        raw: {
          'type': 'rpcResult',
          'requestId': requestId,
          'ok': true,
          'data': const <String, dynamic>{},
        },
      ),
    );
  }

  void emitAgentRunState(String cascadeId, {required bool fullyIdle}) {
    enqueueEvent(
      CoreEvent(
        type: 'streamMessage',
        raw: {
          'streamId': 'agent_state',
          'payload': {
            'update': {
              'conversationId': cascadeId,
              'mainTrajectoryUpdate': {
                'fullyIdle': fullyIdle,
                'status': fullyIdle
                    ? 'CASCADE_RUN_STATUS_IDLE'
                    : 'CASCADE_RUN_STATUS_RUNNING',
              },
            },
          },
        },
      ),
    );
  }
}

class _DesktopAuditController extends HermeticTestController {
  _DesktopAuditController({
    required _DesktopAuditBackend backend,
    super.quotaCacheFile,
  }) : super(backend: backend);

  void setActiveCascadeId(String id) {
    conversationState.activeCascadeId = id;
  }

  void markActiveQuotaDirty() {
    quotaService.markAccountQuotaDirty(activeAccount);
  }

  @override
  List<ProjectItem> projects = const [];

  @override
  List<ProjectItem> get visibleProjects => projects;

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

class _FakeSettingsController extends Fake implements SettingsController {
  @override
  GeminiUserSettings geminiUserSettings = const GeminiUserSettings();
}

typedef _RecordedProcess = ({
  String executable,
  List<String> arguments,
  ProcessStartMode mode,
});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    debugExternalProcessStarter = null;
    debugExternalUriLauncher = null;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel('agy_client/tray'),
      null,
    );
  });

  group('DB-11: system notifications and Linux settings button', () {
    testWidgets(
      'completed turn while in tray shows a system notification on Linux via notify-send',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.linux;
        final spawned = <_RecordedProcess>[];
        debugExternalProcessStarter = (
          String executable,
          List<String> arguments, {
          ProcessStartMode mode = ProcessStartMode.normal,
        }) async {
          spawned.add((
            executable: executable,
            arguments: List<String>.of(arguments),
            mode: mode,
          ));
        };

        final backend = _DesktopAuditBackend(serverState: 'running');
        final ctrl = _DesktopAuditController(backend: backend);
        try {
          await ctrl.initialize();
          ctrl.setActiveCascadeId('conv-1');
          ctrl.setInTray(true);

          backend.emitAgentRunState('conv-1', fullyIdle: false);
          await tester.pump();
          expect(spawned, isEmpty);

          backend.emitAgentRunState('conv-1', fullyIdle: true);
          await tester.pump();
          await pumpUntil(
            () => spawned.any((call) => call.executable == 'notify-send'),
          );

          final call = spawned.singleWhere((c) => c.executable == 'notify-send');
          expect(call.mode, ProcessStartMode.detached);
          expect(
            call.arguments,
            containsAllInOrder(['--', 'Repultion', 'Agent completed response']),
          );
          expect(ctrl.lastError, isNull);
        } finally {
          ctrl.dispose();
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );

    testWidgets(
      'completed turn while visible does not spawn notify-send',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.linux;
        final spawned = <_RecordedProcess>[];
        debugExternalProcessStarter = (
          String executable,
          List<String> arguments, {
          ProcessStartMode mode = ProcessStartMode.normal,
        }) async {
          spawned.add((
            executable: executable,
            arguments: List<String>.of(arguments),
            mode: mode,
          ));
        };

        final backend = _DesktopAuditBackend(serverState: 'running');
        final ctrl = _DesktopAuditController(backend: backend);
        try {
          await ctrl.initialize();
          ctrl.setActiveCascadeId('conv-1');
          expect(ctrl.isInTray, isFalse);

          backend.emitAgentRunState('conv-1', fullyIdle: false);
          await tester.pump();
          backend.emitAgentRunState('conv-1', fullyIdle: true);
          await tester.pump();

          expect(spawned.where((c) => c.executable == 'notify-send'), isEmpty);
          expect(ctrl.inAppNotice, isNull);
        } finally {
          ctrl.dispose();
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );

    testWidgets(
      'unfocused or hidden Linux window triggers notify-send without tray channel via AppLifecycleListener',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.linux;
        final spawned = <_RecordedProcess>[];
        debugExternalProcessStarter = (
          String executable,
          List<String> arguments, {
          ProcessStartMode mode = ProcessStartMode.normal,
        }) async {
          spawned.add((
            executable: executable,
            arguments: List<String>.of(arguments),
            mode: mode,
          ));
        };

        final backend = _DesktopAuditBackend(serverState: 'running');
        final ctrl = _DesktopAuditController(backend: backend);
        try {
          await ctrl.initialize();
          ctrl.setActiveCascadeId('conv-linux');
          expect(ctrl.isInTray, isFalse);
          expect(ctrl.isWindowFocused, isTrue);

          await tester.pumpWidget(AgyClientApp(controller: ctrl));
          await tester.pump();

          // Window loses focus on Linux (GTK inactive) without tray support.
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.inactive,
          );
          await tester.pump();
          expect(ctrl.isWindowFocused, isFalse);

          backend.emitAgentRunState('conv-linux', fullyIdle: false);
          await tester.pump();
          backend.emitAgentRunState('conv-linux', fullyIdle: true);
          await tester.pump();
          await pumpUntil(
            () => spawned.any((call) => call.executable == 'notify-send'),
          );

          final call = spawned.singleWhere((c) => c.executable == 'notify-send');
          expect(call.mode, ProcessStartMode.detached);
          expect(
            call.arguments,
            containsAllInOrder(['--', 'Repultion', 'Agent completed response']),
          );

          // Window regains focus -> subsequent completion must not spawn notify-send.
          spawned.clear();
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
          await tester.pump();
          expect(ctrl.isWindowFocused, isTrue);

          backend.emitAgentRunState('conv-linux', fullyIdle: false);
          await tester.pump();
          backend.emitAgentRunState('conv-linux', fullyIdle: true);
          await tester.pump();
          expect(spawned.where((c) => c.executable == 'notify-send'), isEmpty);
        } finally {
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
          await tester.pumpWidget(const SizedBox.shrink());
          ctrl.dispose();
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );

    test(
      'missing notify-send (ENOENT) is handled without surfacing lastError',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.linux;
        final session = ServerSession()
          ..settings = const ClientSettings(notifyTaskComplete: true);
        final desktop = DesktopService(
          backend: MockAgyCoreBackend(),
          session: session,
          notify: (_, {bool shellVisible = false}) {},
          settings: _FakeSettingsController(),
          reportCaught: (_, _, [_, _ = '']) {},
          reportUserError: (scope, msg, err, [_]) {
            session.lastError = '$msg: $err';
          },
          readInTray: () => true,
          processStarter: (
            String executable,
            List<String> arguments, {
            ProcessStartMode mode = ProcessStartMode.normal,
          }) async {
            throw const ProcessException(
              'notify-send',
              ['--', 'Repultion', 'Done'],
              'No such file or directory',
              2,
            );
          },
        );
        addTearDown(desktop.cancelNotice);

        desktop.triggerNotification(
          isPermission: false,
          message: 'Agent completed response',
        );
        await pumpEventQueue();

        expect(session.lastError, isNull);
        expect(desktop.inAppNotice, isNull);
      },
    );

    test(
      'completed turn while unfocused triggers native OS notification without top banner',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        final sent = <({String title, String body, bool silent})>[];
        final session = ServerSession()
          ..settings = const ClientSettings(notifyTaskComplete: true);
        final desktop = DesktopService(
          backend: MockAgyCoreBackend(),
          session: session,
          notify: (_, {bool shellVisible = false}) {},
          settings: _FakeSettingsController(),
          reportCaught: (_, _, [_, _ = '']) {},
          reportUserError: (_, _, _, [_]) {},
          readInTray: () => false,
          readWindowFocused: () => false,
          showTrayNotification: ({
            required title,
            required body,
            bool silent = true,
          }) async {
            sent.add((title: title, body: body, silent: silent));
          },
        );
        addTearDown(() {
          desktop.cancelNotice();
          debugDefaultTargetPlatformOverride = null;
        });

        desktop.triggerNotification(
          isPermission: false,
          message: 'Agent completed response',
        );
        await pumpEventQueue();

        expect(sent, [
          (title: 'Repultion', body: 'Agent completed response', silent: true),
        ]);
        expect(desktop.inAppNotice, isNull);
      },
    );

    testWidgets(
      'completed turn while in tray sends showNotification over Windows tray channel',
      (tester) async {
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

        final backend = _DesktopAuditBackend(serverState: 'running');
        final ctrl = _DesktopAuditController(backend: backend);
        try {
          await ctrl.initialize();
          ctrl.setActiveCascadeId('conv-1');
          ctrl.setInTray(true);

          backend.emitAgentRunState('conv-1', fullyIdle: false);
          await tester.pump();
          backend.emitAgentRunState('conv-1', fullyIdle: true);
          await tester.pump();
          await pumpUntil(
            () => trayCalls.any((c) => c.method == 'showNotification'),
          );

          final call = trayCalls.singleWhere(
            (c) => c.method == 'showNotification',
          );
          expect(call.arguments, {
            'title': 'Repultion',
            'body': 'Agent completed response',
            'silent': true,
          });
        } finally {
          ctrl.dispose();
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );

    testWidgets(
      'Open System Preferences button is hidden on Linux and shown on Windows',
      (tester) async {
        final ctrl = _DesktopAuditController(backend: _DesktopAuditBackend());
        try {
          await ctrl.initialize();

          debugDefaultTargetPlatformOverride = TargetPlatform.linux;
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: ApplicationSettings(ctrl, ApplicationDraft()),
              ),
            ),
          );
          await tester.pump();
          expect(find.text('Notification settings'), findsOneWidget);
          expect(find.text('Open System Preferences'), findsNothing);

          debugDefaultTargetPlatformOverride = TargetPlatform.windows;
          await tester.pumpWidget(
            MaterialApp(
              key: const ValueKey('win'),
              home: Scaffold(
                body: ApplicationSettings(ctrl, ApplicationDraft()),
              ),
            ),
          );
          await tester.pump();
          expect(find.text('Notification settings'), findsOneWidget);
          expect(find.text('Open System Preferences'), findsOneWidget);
        } finally {
          ctrl.dispose();
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );

    test('openSystemNotificationSettings is a no-op on Linux', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      final calls = <_RecordedProcess>[];
      final session = ServerSession();
      final desktop = DesktopService(
        backend: MockAgyCoreBackend(),
        session: session,
        notify: (_, {bool shellVisible = false}) {},
        settings: _FakeSettingsController(),
        reportCaught: (_, _, [_, _ = '']) {},
        reportUserError: (_, msg, err, [_]) {
          session.lastError = '$msg: $err';
        },
        processStarter: (
          String executable,
          List<String> arguments, {
          ProcessStartMode mode = ProcessStartMode.normal,
        }) async {
          calls.add((
            executable: executable,
            arguments: List<String>.of(arguments),
            mode: mode,
          ));
        },
      );

      await desktop.openSystemNotificationSettings();

      expect(calls, isEmpty);
      expect(session.lastError, isNull);
    });
  });

  group('DB-12: external opener processes start detached', () {
    test('DesktopService external openers use ProcessStartMode.detached', () async {
      final calls = <_RecordedProcess>[];
      var failFirstWt = true;
      final session = ServerSession();
      final desktop = DesktopService(
        backend: MockAgyCoreBackend(),
        session: session,
        notify: (_, {bool shellVisible = false}) {},
        settings: _FakeSettingsController(),
        reportCaught: (_, _, [_, _ = '']) {},
        reportUserError: (_, _, _, [_]) {},
        processStarter: (
          String executable,
          List<String> arguments, {
          ProcessStartMode mode = ProcessStartMode.normal,
        }) async {
          calls.add((
            executable: executable,
            arguments: List<String>.of(arguments),
            mode: mode,
          ));
          if (failFirstWt && executable == 'wt.exe') {
            failFirstWt = false;
            throw const ProcessException('wt.exe', [], 'not found', 2);
          }
        },
      );

      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      await desktop.openWslTerminal('Ubuntu-24.04');
      await desktop.openWslFiles('Ubuntu-24.04');
      await desktop.openSystemNotificationSettings();
      await desktop.launchExternalUrl('https://example.com');

      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      await desktop.openSystemNotificationSettings();

      expect(calls, isNotEmpty);
      expect(
        calls.map((c) => c.executable).toList(),
        [
          'wt.exe',
          'cmd.exe',
          'explorer.exe',
          'explorer.exe',
          'rundll32.exe',
          'open',
        ],
      );
      for (final call in calls) {
        expect(
          call.mode,
          ProcessStartMode.detached,
          reason: '${call.executable} ${call.arguments} must start detached',
        );
      }
    });

    testWidgets(
      'FilePreviews Reveal and SettingsPage open folder start detached',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.linux;
        final calls = <_RecordedProcess>[];
        debugExternalProcessStarter = (
          String executable,
          List<String> arguments, {
          ProcessStartMode mode = ProcessStartMode.normal,
        }) async {
          calls.add((
            executable: executable,
            arguments: List<String>.of(arguments),
            mode: mode,
          ));
        };

        final tmp = await tester.runAsync(
          () => Directory.systemTemp.createTemp('agy_db12_'),
        );
        addTearDown(() {
          if (tmp != null && tmp.existsSync()) {
            tmp.deleteSync(recursive: true);
          }
        });
        final samplePdf = p.join(tmp!.path, 'report.pdf');
        final ctrl = _DesktopAuditController(backend: _DesktopAuditBackend())
          ..projects = [
            ProjectItem(
              id: 'proj-1',
              name: 'Demo',
              workspaceUris: [Uri.directory(tmp.path).toString()],
            ),
          ];
        try {
          final previews = FilePreviews(() => ctrl);
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: Builder(
                  builder: (context) =>
                      previews.buildBinaryFileCard(context, samplePdf, 1024),
                ),
              ),
            ),
          );

          await tester.tap(find.text('Reveal in File Manager'));
          await tester.pump();
          await tester.tap(find.text('Open Externally'));
          await tester.pump();

          expect(calls, hasLength(2));
          expect(calls[0].mode, ProcessStartMode.detached);
          expect(calls[1].mode, ProcessStartMode.detached);

          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: SettingsPage(controller: ctrl, onBackToChat: () {}),
              ),
            ),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.text('Demo'));
          await tester.pumpAndSettle();
          await tester.tap(find.text(openFolderLabel()));
          await tester.pump();

          expect(calls, hasLength(3));
          expect(calls[2].mode, ProcessStartMode.detached);
          expect(calls[2].arguments, [tmp.path]);
        } finally {
          ctrl.dispose();
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );

    testWidgets(
      'ApplicationSettings SSH launch uses startDetachedProcess',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        final calls = <_RecordedProcess>[];
        debugExternalProcessStarter = (
          String executable,
          List<String> arguments, {
          ProcessStartMode mode = ProcessStartMode.normal,
        }) async {
          calls.add((
            executable: executable,
            arguments: List<String>.of(arguments),
            mode: mode,
          ));
        };

        final ctrl = _DesktopAuditController(backend: _DesktopAuditBackend());
        try {
          await ctrl.initialize();
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: ApplicationSettings(ctrl, ApplicationDraft()),
              ),
            ),
          );
          await tester.pump();
          final connectHostButton = find.text('Connect host…');
          await tester.ensureVisible(connectHostButton);
          await tester.pumpAndSettle();
          await tester.tap(connectHostButton);
          await tester.pumpAndSettle();
          await tester.enterText(find.byType(TextField).last, 'dev@192.168.1.10');
          await tester.tap(find.text('Connect'));
          await tester.pumpAndSettle();

          expect(calls, hasLength(1));
          expect(calls.single.mode, ProcessStartMode.detached);
          expect(calls.single.arguments, contains('dev@192.168.1.10'));
        } finally {
          ctrl.dispose();
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );
  });

  group('DB-13: open externally asks before running executables', () {
    test(
      'isExecutableFilePath checks required extensions case-insensitively and Windows trailing dots/spaces',
      () {
        const extensions = [
          '.exe',
          '.bat',
          '.cmd',
          '.ps1',
          '.lnk',
          '.desktop',
          '.sh',
          '.msi',
          '.com',
          '.scr',
        ];
        for (final ext in extensions) {
          expect(
            isExecutableFilePath('/tmp/payload$ext', isWindows: false),
            isTrue,
            reason: 'POSIX $ext should be treated as executable',
          );
          expect(
            isExecutableFilePath(
              'C:\\work\\PAYLOAD${ext.toUpperCase()}',
              isWindows: true,
            ),
            isTrue,
            reason: 'Windows ${ext.toUpperCase()} should be treated as executable',
          );
        }
        expect(
          isExecutableFilePath(r'C:\work\run.BAT. .', isWindows: true),
          isTrue,
        );
        expect(
          isExecutableFilePath(r'C:\work\.exe', isWindows: true),
          isTrue,
        );
        expect(
          isExecutableFilePath(r'C:\work\.EXE. .', isWindows: true),
          isTrue,
        );
        expect(
          isExecutableFilePath('/tmp/.sh', isWindows: false),
          isTrue,
        );
        expect(
          isExecutableFilePath('/tmp/.sh.', isWindows: false),
          isFalse,
        );
        expect(
          isExecutableFilePath('/tmp/.gitignore', isWindows: false),
          isFalse,
        );
        expect(
          isExecutableFilePath('/tmp/run.sh.', isWindows: false),
          isFalse,
        );
        expect(
          isExecutableFilePath('/tmp/archive.zip', isWindows: false),
          isFalse,
        );
        expect(
          isExecutableFilePath(r'C:\work\readme.txt', isWindows: true),
          isFalse,
        );
      },
    );

    testWidgets(
      'FilePreviews asks before running executables: Cancel aborts, Enter is safe, Reveal reveals, Run anyway launches detached',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.linux;
        final calls = <_RecordedProcess>[];
        debugExternalProcessStarter = (
          String executable,
          List<String> arguments, {
          ProcessStartMode mode = ProcessStartMode.normal,
        }) async {
          calls.add((
            executable: executable,
            arguments: List<String>.of(arguments),
            mode: mode,
          ));
        };

        final ctrl = _DesktopAuditController(backend: _DesktopAuditBackend());
        try {
          final previews = FilePreviews(() => ctrl);
          const scriptPath = '/tmp/project/run.sh';
          final expectedReveal = buildRevealInFileManagerCommand(scriptPath)!;
          final expectedOpen = buildExternalFileOpenCommand(scriptPath)!;

          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: Builder(
                  builder: (context) =>
                      previews.buildBinaryFileCard(context, scriptPath, 64),
                ),
              ),
            ),
          );

          // Cancel leaves no process launched.
          await tester.tap(find.text('Open Externally'));
          await tester.pumpAndSettle();
          expect(find.text('Open executable file?'), findsOneWidget);
          final runButton = tester.widget<TextButton>(
            find.widgetWithText(TextButton, 'Run anyway'),
          );
          expect(runButton.autofocus, isFalse);
          await tester.tap(find.text('Cancel'));
          await tester.pumpAndSettle();
          expect(calls, isEmpty);

          // Accidental Enter must not execute the file.
          await tester.tap(find.text('Open Externally'));
          await tester.pumpAndSettle();
          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
          await tester.pumpAndSettle();
          for (final call in calls) {
            expect(
              call.arguments,
              isNot(equals(expectedOpen.arguments)),
              reason: 'Pressing Enter must not execute the file directly',
            );
          }
          calls.clear();

          // Reveal opens the containing folder.
          await tester.tap(find.text('Open Externally'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('Reveal in folder'));
          await tester.pumpAndSettle();
          expect(calls, hasLength(1));
          expect(calls.single.mode, ProcessStartMode.detached);
          expect(calls.single.executable, expectedReveal.executable);
          expect(calls.single.arguments, expectedReveal.arguments);

          // Run anyway explicitly launches the file detached.
          await tester.tap(find.text('Open Externally'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('Run anyway'));
          await tester.pumpAndSettle();
          expect(calls, hasLength(2));
          expect(calls.last.mode, ProcessStartMode.detached);
          expect(calls.last.executable, expectedOpen.executable);
          expect(calls.last.arguments, expectedOpen.arguments);
        } finally {
          ctrl.dispose();
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );
  });

  group('DB-15: exit request flushes quota cache and shuts the core down', () {
    testWidgets(
      'exit request flushes pending quota cache and ui prefs and shuts core down',
      (tester) async {
        final tmp = await tester.runAsync(
          () => Directory.systemTemp.createTemp('agy_db15_'),
        );
        addTearDown(() {
          if (tmp != null && tmp.existsSync()) {
            tmp.deleteSync(recursive: true);
          }
        });
        final cacheFile = File(p.join(tmp!.path, 'quotas.json'));
        final backend = _DesktopAuditBackend();
        final ctrl = _DesktopAuditController(
          backend: backend,
          quotaCacheFile: cacheFile,
        );
        try {
          await ctrl.initialize(dataDir: tmp.path);
          ctrl.markActiveQuotaDirty();
          await tester.runAsync(() async { ctrl.setInspectorWidth(420); });
          // Debounce is 250ms, so the cache file must not exist yet.
          expect(cacheFile.existsSync(), isFalse);

          await tester.pumpWidget(AgyClientApp(controller: ctrl));
          await tester.pump();

          final response = await tester.runAsync(
            () => tester.binding.handleRequestAppExit(),
          );
          expect(response, AppExitResponse.exit);
          expect(backend.shutdownCalls, 1);
          expect(cacheFile.existsSync(), isTrue);
          final decoded =
              jsonDecode(cacheFile.readAsStringSync()) as Map<String, dynamic>;
          expect(decoded['version'], 1);

          final prefsFile = File(p.join(tmp.path, 'ui_preferences.json'));
          expect(prefsFile.existsSync(), isTrue);

          // Subsequent controller dispose must not shut down the backend a second time.
          ctrl.dispose();
          expect(backend.shutdownCalls, 1);
        } finally {
          ctrl.dispose();
        }
      },
    );

    test('prepareForExit times out hanging settings flush and shuts core down', () async {
      final hang = Completer<ClientSettings>();
      final backend = _DesktopAuditBackend();
      final ctrl = _DesktopAuditController(backend: backend);
      addTearDown(ctrl.dispose);
      ctrl.debugPersistClientSettings = (_, _) => hang.future;

      await ctrl.initialize();
      ctrl.updateClientSettings(
        ctrl.settings.copyWith(sendKeyMode: 'ctrl_enter'),
      );

      await ctrl.prepareForExit(flushTimeout: const Duration(milliseconds: 50));
      expect(backend.shutdownCalls, 1);
      if (!hang.isCompleted) {
        hang.complete(ctrl.settings);
      }
      await pumpEventQueue();
    });

    testWidgets(
      'Windows tray onQuitRequested flushes quota cache and shuts core down',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        final tmp = Directory.systemTemp.createTempSync('agy_db15_win_');
        addTearDown(() {
          if (tmp.existsSync()) {
            tmp.deleteSync(recursive: true);
          }
        });
        final cacheFile = File(p.join(tmp.path, 'quotas.json'));
        final backend = _DesktopAuditBackend();
        final ctrl = _DesktopAuditController(
          backend: backend,
          quotaCacheFile: cacheFile,
        );
        try {
          await ctrl.initialize(dataDir: tmp.path);
          ctrl.markActiveQuotaDirty();
          expect(cacheFile.existsSync(), isFalse);

          const channel = MethodChannel('agy_client/tray');
          final message = channel.codec.encodeMethodCall(
            const MethodCall('onQuitRequested'),
          );
          final messenger = tester.binding.defaultBinaryMessenger;
          final reply = await tester.runAsync(
            () => messenger.handlePlatformMessage(
              channel.name,
              message,
              null,
            ),
          );
          expect(reply, isNotNull);
          expect(cacheFile.existsSync(), isTrue);
          expect(backend.shutdownCalls, 1);
        } finally {
          ctrl.dispose();
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );

    test(
      'prepareForExit flushes quota updates marked during settings flush',
      () async {
        final tmp = Directory.systemTemp.createTempSync('agy_db15_late_quota_');
        addTearDown(() {
          if (tmp.existsSync()) {
            tmp.deleteSync(recursive: true);
          }
        });
        final cacheFile = File(p.join(tmp.path, 'quotas.json'));
        final persistGate = Completer<ClientSettings>();
        final backend = _DesktopAuditBackend();
        final ctrl = _DesktopAuditController(
          backend: backend,
          quotaCacheFile: cacheFile,
        );
        addTearDown(ctrl.dispose);
        ctrl.debugPersistClientSettings = (_, _) => persistGate.future;

        await ctrl.initialize(dataDir: tmp.path);
        ctrl.updateClientSettings(
          ctrl.settings.copyWith(sendKeyMode: 'ctrl_enter'),
        );

        final exitFuture = ctrl.prepareForExit(
          flushTimeout: const Duration(seconds: 5),
        );
        // Simulate a quota becoming dirty while awaiting settings flush.
        ctrl.markActiveQuotaDirty();
        expect(cacheFile.existsSync(), isFalse);

        persistGate.complete(ctrl.settings);
        await exitFuture;

        expect(cacheFile.existsSync(), isTrue);
        expect(backend.shutdownCalls, 1);
      },
    );

    test(
      'Windows runner quit fallback timer ID does not collide with resize timer ID',
      () {
        final win32Source =
            File('windows/runner/win32_window.cpp').readAsStringSync();
        final flutterSource =
            File('windows/runner/flutter_window.cpp').readAsStringSync();

        final resizeMatch = RegExp(
          r'kResizeTimerId\s*=\s*(\d+)',
        ).firstMatch(win32Source);
        final quitMatch = RegExp(
          r'kQuitFallbackTimerId\s*=\s*(\d+)',
        ).firstMatch(flutterSource);
        expect(resizeMatch, isNotNull);
        expect(quitMatch, isNotNull);
        expect(
          int.parse(quitMatch!.group(1)!),
          isNot(int.parse(resizeMatch!.group(1)!)),
        );
        expect(
          flutterSource,
          contains('wparam == kQuitFallbackTimerId && quit_requested_'),
        );
        expect(flutterSource, contains('static_cast<size_t>(INT_MAX)'));
        expect(flutterSource, contains('if (written <= 0) return {};'));
        expect(flutterSource, contains('Expected string title'));
      },
    );

    test(
      'notifySound plays Antigravity cascadeDone/actionRequired with silent OS toast',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        final backend = _DesktopAuditBackend();
        final sent = <({String title, String body, bool silent})>[];
        final session = ServerSession()
          ..settings = const ClientSettings(
            notifyTaskComplete: true,
            notifyPermissionPrompt: true,
            notifySound: true,
          );
        final settings = _FakeSettingsController()
          ..geminiUserSettings = const GeminiUserSettings(agentSoundVolume: 65);
        final desktop = DesktopService(
          backend: backend,
          session: session,
          notify: (_, {bool shellVisible = false}) {},
          settings: settings,
          reportCaught: (_, _, [_, _ = '']) {},
          reportUserError: (_, _, _, [_]) {},
          readInTray: () => false,
          readWindowFocused: () => false,
          showTrayNotification: ({
            required title,
            required body,
            bool silent = true,
          }) async {
            sent.add((title: title, body: body, silent: silent));
          },
        );
        addTearDown(() {
          desktop.cancelNotice();
          debugDefaultTargetPlatformOverride = null;
        });

        desktop.triggerNotification(
          isPermission: false,
          message: 'Agent completed response',
        );
        desktop.triggerNotification(
          isPermission: true,
          message: 'Agent is waiting for your confirmation',
        );
        await pumpEventQueue();

        expect(backend.playedSounds, [
          (kind: 'cascadeDone', volume: 0.65),
          (kind: 'actionRequired', volume: 0.65),
        ]);
        expect(sent.every((n) => n.silent), isTrue);
      },
    );

    test(
      'focused in-view completion suppresses both sound and OS notification',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        final backend = _DesktopAuditBackend();
        final sent = <({String title, String body, bool silent})>[];
        final session = ServerSession()
          ..settings = const ClientSettings(
            notifyTaskComplete: true,
            notifySound: true,
          );
        final desktop = DesktopService(
          backend: backend,
          session: session,
          notify: (_, {bool shellVisible = false}) {},
          settings: _FakeSettingsController(),
          reportCaught: (_, _, [_, _ = '']) {},
          reportUserError: (_, _, _, [_]) {},
          readInTray: () => false,
          readWindowFocused: () => true,
          showTrayNotification: ({
            required title,
            required body,
            bool silent = true,
          }) async {
            sent.add((title: title, body: body, silent: silent));
          },
        );
        addTearDown(() {
          desktop.cancelNotice();
          debugDefaultTargetPlatformOverride = null;
        });

        desktop.triggerNotification(
          isPermission: false,
          message: 'Agent completed response',
          isConversationInView: true,
        );
        await pumpEventQueue();

        expect(backend.playedSounds, isEmpty);
        expect(sent, isEmpty);
        expect(desktop.inAppNotice, isNull);
      },
    );

    testWidgets(
      'idle transition with running background task or user cancellation does not notify',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        final backend = _DesktopAuditBackend(serverState: 'running');
        final ctrl = _DesktopAuditController(backend: backend);
        final trayCalls = <MethodCall>[];
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          const MethodChannel('agy_client/tray'),
          (call) async {
            trayCalls.add(call);
            return null;
          },
        );
        try {
          await ctrl.initialize();
          ctrl.updateClientSettings(ctrl.settings.copyWith(notifySound: true));
          ctrl.setActiveCascadeId('conv-1');
          ctrl.setInTray(true);

          // Case 1: background task still running when agent goes idle.
          backend.enqueueEvent(
            CoreEvent(
              type: 'streamMessage',
              raw: {
                'streamId': 'agent_state',
                'payload': {
                  'update': {
                    'conversationId': 'conv-1',
                    'backgroundTasksUpdate': {
                      'backgroundTasks': [
                        {
                          'taskSnapshot': {
                            'taskId': 't-1',
                            'toolSummary': 'Run build',
                          },
                          'status': 'RUNNING',
                        },
                      ],
                    },
                    'mainTrajectoryUpdate': {
                      'fullyIdle': false,
                      'status': 'CASCADE_RUN_STATUS_RUNNING',
                    },
                  },
                },
              },
            ),
          );
          await tester.pump(const Duration(milliseconds: 10));
          expect(ctrl.activeBackgroundTaskCount, 1);
          backend.emitAgentRunState('conv-1', fullyIdle: true);
          await tester.pump(const Duration(milliseconds: 10));

          expect(backend.playedSounds, isEmpty);
          expect(
            trayCalls.where((c) => c.method == 'showNotification'),
            isEmpty,
          );

          // Clear task and simulate user cancel.
          backend.enqueueEvent(
            CoreEvent(
              type: 'streamMessage',
              raw: {
                'streamId': 'agent_state',
                'payload': {
                  'update': {
                    'conversationId': 'conv-1',
                    'backgroundTasksUpdate': {'backgroundTasks': []},
                    'mainTrajectoryUpdate': {
                      'fullyIdle': false,
                      'status': 'CASCADE_RUN_STATUS_RUNNING',
                    },
                  },
                },
              },
            ),
          );
          await tester.pump(const Duration(milliseconds: 10));
          expect(ctrl.activeBackgroundTaskCount, 0);
          final cancelFuture = ctrl.cancelActiveCascade();
          await tester.pump(const Duration(milliseconds: 10));
          backend.emitAgentRunState('conv-1', fullyIdle: true);
          await tester.pump(const Duration(milliseconds: 10));
          await tester.pump(const Duration(milliseconds: 10));
          await cancelFuture;

          expect(backend.playedSounds, isEmpty);
          expect(
            trayCalls.where((c) => c.method == 'showNotification'),
            isEmpty,
          );
        } finally {
          ctrl.dispose();
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );
  });
}
