import 'dart:async';

import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/session.dart';
import 'package:agy_client/ui/app_shell.dart';
import 'package:agy_client/ui/pages/inspector/overview.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/composer_popovers.dart';
import 'package:agy_client/ui/widgets/create_project_dialog.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _SshFakeBackend extends FakeNativeBackend {
  _SshFakeBackend()
    : super(
        initialSettings: const ClientSettings(autoStartServer: false),
        nativeLoaded: false,
        supportsEventWakeup: true,
        serverState: 'running',
      );

  final rpcServices = <(String service, String method)>[];
  String? activeConnectStreamId;
  final promptResponses = <(String remoteId, String response)>[];
  final disconnectedRemotes = <String>[];

  void reply(String requestId, {Map<String, dynamic> data = const {}}) {
    enqueueEvent(
      CoreEvent(
        type: 'rpcResult',
        raw: {'requestId': requestId, 'ok': true, 'data': data},
      ),
    );
  }

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    rpcServices.add((service, method));
    if (service == kRemotingService && method == 'ListRemotes') {
      reply(
        requestId,
        data: {
          'remotes': [
            {
              'remoteMultiHop': 'ssh://devbox',
              'name': 'devbox',
              'description': 'Primary Linux dev box',
              'type': 'ssh',
            },
          ],
        },
      );
      return;
    }
    if (service == kRemotingService && method == 'ListConnectedRemotes') {
      reply(requestId, data: const {'remotes': <String, dynamic>{}});
      return;
    }
    if (service == kRemotingService && method == 'RespondToPrompt') {
      promptResponses.add((
        body['remoteId']?.toString() ?? '',
        body['response']?.toString() ?? '',
      ));
      reply(requestId);
      if (activeConnectStreamId != null) {
        enqueueEvent(
          CoreEvent(
            type: 'streamMessage',
            raw: {
              'streamId': activeConnectStreamId,
              'payload': {
                'remoteId': 'rem-42',
                'status': {'code': 0, 'message': 'Connected'},
              },
            },
          ),
        );
      }
      return;
    }
    if (service == kRemotingService && method == 'DisconnectRemote') {
      disconnectedRemotes.add(body['remoteId']?.toString() ?? '');
      reply(requestId);
      return;
    }
    reply(requestId);
  }

  @override
  void startStream(
    String streamId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    rpcServices.add((service, method));
    if (service == kRemotingService && method == 'ConnectRemote') {
      activeConnectStreamId = streamId;
      enqueueEvent(
        CoreEvent(
          type: 'streamMessage',
          raw: {
            'streamId': streamId,
            'payload': {
              'remoteId': 'rem-42',
              'prompt': {
                'message': 'Enter SSH passphrase for devbox:',
                'isSecret': true,
              },
            },
          },
        ),
      );
    }
  }
}

class _TestSshController extends HermeticTestController {
  _TestSshController(_SshFakeBackend backend) : super(backend: backend);

  @override
  Future<void> refreshWslDistros() async {}
}

Widget _wrap(Widget child) {
  return MaterialApp(
    theme: buildAgyTheme(
      brightness: Brightness.dark,
      seedColor: const Color(kAgyDefaultSeedArgb),
    ),
    home: Scaffold(body: child),
  );
}

void main() {
  test('SSH multi-hop normalization and ServerSession routing work 1:1', () {
    expect(normalizeSshMultiHop('devbox'), 'ssh://devbox');
    expect(normalizeSshMultiHop('user@10.0.0.5:2222'), 'ssh://user@10.0.0.5:2222');
    expect(normalizeSshMultiHop('ssh://prod-vm'), 'ssh://prod-vm');
    expect(normalizeSshMultiHop('-oProxyCommand=bad'), isNull);
    expect(normalizeSshMultiHop('bad host'), isNull);
    expect(sshHostLabelFromMultiHop('ssh://user@devbox'), 'user@devbox');

    final hosts = parseAutodetectedSshConfigHosts('''
# Comment
Host devbox prod-1 *
  HostName 10.0.0.10
Host !excluded
Host staging.internal
''');
    expect(hosts, ['devbox', 'prod-1', 'staging.internal']);

    final session = ServerSession()..activeRemoteId = 'rem/42';
    expect(
      session.resolveServiceForRpc(kLanguageServerService, 'StartCascade'),
      'remote/rem%2F42/$kLanguageServerService',
    );
    expect(
      session.resolveServiceForRpc(kLanguageServerService, 'GetUserStatus'),
      'remote/rem%2F42/$kLanguageServerService',
    );
    expect(
      session.resolveServiceForRpc(
        kLanguageServerService,
        'GetRemoteControlInfo',
      ),
      kLanguageServerService,
    );
    expect(
      session.resolveServiceForRpc(kRemotingService, 'ListRemotes'),
      kRemotingService,
    );
  });

  testWidgets(
    'RemoteController handles ConnectRemote prompt, routes RPCs over /remote/<id>, and disconnects',
    (tester) async {
      final backend = _SshFakeBackend();
      final ctrl = _TestSshController(backend);
      try {
        Future<void> drain() async {
          for (var i = 0; i < 6; i++) {
            await tester.pump(const Duration(milliseconds: 30));
          }
        }

        await ctrl.initialize();
        await drain();
        final refreshFuture = ctrl.refreshRemotes();
        await drain();
        await refreshFuture;

        expect(
          ctrl.availableRemotes.any((r) => r.remoteMultiHop == 'ssh://devbox'),
          isTrue,
        );

        final connecting = ctrl.connectRemote('devbox');
        await drain();
        expect(ctrl.isConnectingRemote, isTrue);
        expect(ctrl.pendingRemotePrompt, isNotNull);
        expect(ctrl.pendingRemotePrompt!.isSecret, isTrue);

        final promptFuture = ctrl.respondToRemotePrompt('super-secret');
        await drain();
        expect(await promptFuture, isTrue);

        final res = await connecting;
        expect(res.ok, isTrue);
        expect(res.remoteId, 'rem-42');
        await drain();

        expect(ctrl.isSshRemoteActive, isTrue);
        expect(ctrl.activeRemoteId, 'rem-42');
        expect(
          backend.rpcServices.any(
            (e) => e.$1 == 'remote/rem-42/$kLanguageServerService',
          ),
          isTrue,
        );

        final disconnectFuture = ctrl.disconnectRemote('rem-42');
        await drain();
        expect(await disconnectFuture, isTrue);
        expect(ctrl.isSshRemoteActive, isFalse);
        expect(backend.disconnectedRemotes, ['rem-42']);
      } finally {
        ctrl.dispose();
      }
    },
  );

  testWidgets(
    'EnvironmentPickerButton shows This Computer, Remote, SSH hosts, and Connect to SSH Host',
    (tester) async {
      String? selectedEnv;
      var openedConnectDialog = false;

      await tester.pumpWidget(
        _wrap(
          Center(
            child: EnvironmentPickerButton(
              isCloud: false,
              availableSshRemotes: const [
                RemoteHostDescriptor(
                  remoteMultiHop: 'ssh://gpu-box',
                  name: 'gpu-box',
                ),
              ],
              onSelected: (mode) => selectedEnv = mode,
              onConnectSshHost: () => openedConnectDialog = true,
            ),
          ),
        ),
      );

      await tester.tap(find.text('This Computer'));
      await tester.pumpAndSettle();

      expect(find.text('Remote'), findsOneWidget);
      expect(find.text('SSH Hosts'), findsOneWidget);
      expect(find.text('gpu-box'), findsOneWidget);
      expect(find.text('Connect to SSH Host…'), findsOneWidget);

      await tester.tap(find.text('Connect to SSH Host…'));
      await tester.pumpAndSettle();
      expect(openedConnectDialog, isTrue);
      expect(selectedEnv, isNull);
    },
  );

  testWidgets(
    'CreateProjectDialog exposes This Computer, SSH, and Remote segments',
    (tester) async {
      final ctrl = _TestSshController(_SshFakeBackend());
      addTearDown(ctrl.dispose);

      await tester.pumpWidget(
        _wrap(
          Builder(
            builder: (context) => ElevatedButton(
              onPressed: () =>
                  unawaited(showCreateProjectDialog(context: context, controller: ctrl)),
              child: const Text('Open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();

      expect(find.text('This Computer'), findsOneWidget);
      expect(find.text('SSH'), findsOneWidget);
      expect(find.text('Remote'), findsOneWidget);

      await tester.tap(find.text('SSH'));
      await tester.pumpAndSettle();
      expect(find.text('No SSH host connected'), findsOneWidget);
      expect(find.text('Remote Folder Path'), findsOneWidget);
    },
  );

  testWidgets(
    'AgyAppShell opens Overview as a floating overlay without mounting InspectorPanel',
    (tester) async {
      final backend = _SshFakeBackend();
      final ctrl = _TestSshController(backend);
      try {
        await ctrl.initialize();
        await tester.pump(const Duration(milliseconds: 50));

        tester.view.physicalSize = const Size(1280, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildAgyTheme(
              brightness: Brightness.dark,
              seedColor: const Color(kAgyDefaultSeedArgb),
            ),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: true),
              child: child!,
            ),
            home: AgyAppShell(controller: ctrl),
          ),
        );
        await tester.pumpAndSettle();

        // Open Overview via Ctrl+Shift+O.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyO);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();

        expect(find.byType(OverviewFloatingOverlay), findsOneWidget);
        expect(find.byType(InspectorPanel), findsNothing);
        expect(find.byTooltip('Customize Sections'), findsOneWidget);

        // Clicking Files inside floating Overview closes the overlay and opens InspectorPanel.
        await tester.tap(find.text('Files'));
        await tester.pumpAndSettle();
        expect(find.byType(OverviewFloatingOverlay), findsNothing);
        expect(find.byType(InspectorPanel), findsOneWidget);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        ctrl.dispose();
      }
    },
  );
}
