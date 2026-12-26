import 'dart:io';

import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/controllers/settings.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/services/desktop.dart';
import 'package:agy_client/core/session.dart';
import 'package:agy_client/main.dart' show parseWorkspaceArg;
import 'package:flutter_test/flutter_test.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _FakeSettingsController extends Fake implements SettingsController {}

void main() {
  test('openNewWindow passes --new-window and the workspace', () async {
    final calls =
        <({String executable, List<String> arguments, ProcessStartMode mode})>[];
    final session = ServerSession();
    var notified = 0;
    final desktop = DesktopService(
      backend: MockAgyCoreBackend(),
      session: session,
      notify: (_, {bool shellVisible = false}) => notified++,
      settings: _FakeSettingsController(),
      reportCaught: (_, _, [_, _ = '']) {},
      reportUserError: (_, _, _, [_]) {},
      processStarter:
          (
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

    await desktop.openNewWindow(workspaceUri: 'file:///tmp/project');
    await desktop.openNewWindow();
    await desktop.openNewWindow(workspaceUri: '');

    expect(calls, hasLength(3));
    expect(calls[0].executable, Platform.resolvedExecutable);
    expect(calls[0].arguments, [
      '--new-window',
      '--workspace',
      'file:///tmp/project',
    ]);
    expect(calls[0].mode, ProcessStartMode.detached);
    expect(calls[1].executable, Platform.resolvedExecutable);
    expect(calls[1].arguments, ['--new-window']);
    expect(calls[1].mode, ProcessStartMode.detached);
    expect(calls[2].arguments, ['--new-window']);
    expect(calls[2].mode, ProcessStartMode.detached);
    expect(session.lastError, isNull);
    expect(notified, 0);
  });

  test('openNewWindow records launch failures on session.lastError', () async {
    final session = ServerSession();
    var notified = 0;
    final desktop = DesktopService(
      backend: MockAgyCoreBackend(),
      session: session,
      notify: (_, {bool shellVisible = false}) => notified++,
      settings: _FakeSettingsController(),
      reportCaught: (_, _, [_, _ = '']) {},
      reportUserError: (_, _, _, [_]) {},
      processStarter:
          (
            String executable,
            List<String> arguments, {
            ProcessStartMode mode = ProcessStartMode.normal,
          }) async {
            throw const ProcessException('repultion', ['--new-window'], 'boom');
          },
    );

    await desktop.openNewWindow();

    expect(session.lastError, contains('Failed to open new window:'));
    expect(notified, 1);
  });

  test(
    'busy account server status error reaches controller lastError verbatim',
    () async {
      final backend = FakeNativeBackend(supportsEventWakeup: true);
      final ctrl = createHermeticController(backend: backend);
      addTearDown(ctrl.dispose);

      await ctrl.initialize();
      backend.enqueueEvent(
        CoreEvent(
          type: 'serverStatus',
          raw: const {
            'status': {
              'state': 'error',
              'lastError': 'Account is open in another Repultion window',
            },
          },
        ),
      );
      await pumpEventQueue();

      expect(ctrl.serverStatus.state, 'error');
      expect(ctrl.lastError, 'Account is open in another Repultion window');
    },
  );

  test('workspace argument accepts equals form', () {
    expect(
      parseWorkspaceArg(['--workspace', 'file:///tmp/project']),
      'file:///tmp/project',
    );
    expect(
      parseWorkspaceArg(['--workspace=file:///tmp/project']),
      'file:///tmp/project',
    );
    expect(
      parseWorkspaceArg(['--new-window', '--workspace=file:///tmp/a=b']),
      'file:///tmp/a=b',
    );
    expect(parseWorkspaceArg(['--workspace=']), isNull);
    expect(parseWorkspaceArg(['--workspace=', '--new-window']), isNull);
    expect(
      parseWorkspaceArg(['--workspace=', '--workspace=file:///tmp/ok']),
      'file:///tmp/ok',
    );
    expect(parseWorkspaceArg(['--workspace', '', '--new-window']), isNull);
    expect(parseWorkspaceArg(['--workspace', '', 'file:///ignored']), isNull);
    expect(parseWorkspaceArg(['--workspace']), isNull);
    expect(parseWorkspaceArg(['--workspace-dir=file:///tmp/nope']), isNull);
  });

  test('native runner contracts for CMake, tray, drop, and workspace args', () async {
    final flutterWindowH =
        await File('windows/runner/flutter_window.h').readAsString();
    final flutterWindowCpp =
        await File('windows/runner/flutter_window.cpp').readAsString();
    final winMainCpp = await File('windows/runner/main.cpp').readAsString();
    final linuxAppCc =
        await File('linux/runner/my_application.cc').readAsString();
    final linuxCmake = await File('linux/CMakeLists.txt').readAsString();
    final windowsCmake = await File('windows/CMakeLists.txt').readAsString();

    expect(flutterWindowH, contains('taskbar_created_message_'));
    expect(flutterWindowCpp, contains('RegisterWindowMessageW(L"TaskbarCreated")'));
    expect(
      flutterWindowCpp,
      matches(RegExp(r'tray_icon_added_\s*=\s*false;\s*CreateTrayIcon\(\);')),
    );
    expect(flutterWindowCpp, contains('ChangeWindowMessageFilterEx('));
    expect(
      flutterWindowCpp,
      contains('ChangeWindowMessageFilterEx(GetHandle(), activate_instance_message_'),
    );
    expect(flutterWindowCpp, contains('MB_ERR_INVALID_CHARS'));
    expect(flutterWindowCpp, contains('if (!tray_channel_)'));
    expect(winMainCpp, contains('"--workspace="'));
    expect(winMainCpp, contains('SendMessageTimeoutW('));
    expect(winMainCpp, contains('return sent != 0 && result != 0;'));
    expect(winMainCpp, contains('WaitForSingleObject(mutex_, 50)'));
    expect(winMainCpp, contains('GetTickCount64()'));
    expect(winMainCpp, contains('kMaxCopyDataWorkspaceBytes'));
    expect(
      winMainCpp,
      contains('send_failed && !ExtractWorkspaceArg(args).empty()'),
    );
    expect(
      winMainCpp,
      contains('PostMessageW(target_hwnd, activate_msg, 0, 0) != 0'),
    );
    expect(linuxAppCc, isNot(contains('gtk_drag_finish(')));
    expect(linuxCmake, contains('FATAL_ERROR'));
    expect(windowsCmake, contains('FATAL_ERROR'));
    expect(windowsCmake, contains('add_custom_target(agy_check_rust_dll'));
    expect(
      windowsCmake,
      contains('add_dependencies(\${BINARY_NAME} agy_check_rust_dll)'),
    );
    expect(
      windowsCmake,
      isNot(contains('add_custom_command(TARGET \${BINARY_NAME}')),
    );
  });
}
