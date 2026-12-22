import 'dart:io';

import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/controllers/settings.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/services/desktop.dart';
import 'package:agy_client/core/session.dart';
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
}
