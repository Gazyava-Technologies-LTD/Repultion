import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/settings/diagnostics.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _DiagnosticsFixBackend extends FakeNativeBackend {
  _DiagnosticsFixBackend({this.authValid = true, this.models = const []})
    : super(
        serverState: 'running',
        nativeLoaded: false,
        supportsEventWakeup: true,
      );

  bool authValid;
  List<Map<String, dynamic>> models;
  final List<({String method, Map<String, dynamic> body})> calls = [];
  final List<({String streamId, String service, String method, Map<String, dynamic> body})>
  startedStreams = [];
  final List<String> stoppedStreams = [];

  @override
  void startStream(
    String streamId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    startedStreams.add((
      streamId: streamId,
      service: service,
      method: method,
      body: Map<String, dynamic>.of(body),
    ));
  }

  @override
  void stopStream(String streamId) {
    stoppedStreams.add(streamId);
  }

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    calls.add((method: method, body: body));
    Map<String, dynamic> data = const {};
    switch (method) {
      case 'GetAuthStatus':
        data = {
          'authResult': {'hasValidAuth': authValid},
        };
      case 'GetUserStatus':
        data = {
          'userStatus': {
            'email': 'dev@example.com',
            if (models.isNotEmpty)
              'cascadeModelConfigData': {'clientModelConfigs': models},
          },
        };
      case 'GetCascadeModelConfigData':
        data = {'clientModelConfigs': models};
      case 'GetSlashCommands':
        data = const {
          'commands': [
            {'name': '/plan', 'description': 'Plan'},
          ],
        };
      case 'GetCascadeTrajectorySteps':
        data = const {'steps': []};
      case 'GetCascadeTrajectoryGeneratorMetadata':
        data = const {'generatorMetadata': []};
      case 'GetAllCascadeTrajectories':
        data = const {'trajectorySummaries': {}};
      default:
        data = const {};
    }
    enqueueEvent(
      CoreEvent.fromJson({
        'type': 'rpcResult',
        'requestId': requestId,
        'ok': true,
        'data': data,
      }),
    );
  }
}

class _TestCtrl extends HermeticTestController {
  _TestCtrl({required _DiagnosticsFixBackend backend})
    : _fixBackend = backend,
      super(backend: backend);

  final _DiagnosticsFixBackend _fixBackend;

  void setBackendCurrentVersion(String version) {
    backendUpdates.applyLocalBackends(version, const []);
  }

  void pushLog(String line) {
    _fixBackend.enqueueEvent(
      CoreEvent.fromJson({'type': 'logLine', 'line': line}),
    );
  }
}

void main() {
  Future<void> flush() async {
    for (var i = 0; i < 6; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  test('GetSlashCommands sends planModel in plannerConfig and skips disabled/empty models', () async {
    final backend = _DiagnosticsFixBackend(
      authValid: true,
      models: const [
        {
          'label': 'Disabled Legacy',
          'modelId': 'MODEL_DISABLED',
          'modelOrAlias': {'model': 'MODEL_DISABLED'},
          'disabled': true,
        },
      ],
    );
    final ctrl = _TestCtrl(backend: backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await ctrl.refreshModels();
    await flush();

    // Only a disabled model is loaded -> must not send GetSlashCommands.
    expect(backend.calls.where((c) => c.method == 'GetSlashCommands'), isEmpty);

    // Once an enabled model loads, GetSlashCommands includes both planModel and requestedModel.
    backend.models = const [
      {
        'label': 'Gemini 4 Neon (High)',
        'modelId': 'MODEL_NEON_HIGH',
        'modelOrAlias': {'model': 'MODEL_NEON_HIGH'},
        'isRecommended': true,
      },
    ];
    await ctrl.refreshModels();
    await flush();

    final slashCalls = backend.calls
        .where((c) => c.method == 'GetSlashCommands')
        .toList();
    expect(slashCalls, hasLength(1));
    final plannerConfig =
        (slashCalls.single.body['cascadeConfig'] as Map)['plannerConfig'] as Map;
    expect(plannerConfig['planModel'], 'MODEL_NEON_HIGH');
    expect(plannerConfig['requestedModel'], {'model': 'MODEL_NEON_HIGH'});
  });

  test('selecting the same conversation does not tear down and restart live agent_state stream', () async {
    final backend = _DiagnosticsFixBackend(
      authValid: true,
      models: const [
        {
          'label': 'Gemini 4 Neon (High)',
          'modelId': 'MODEL_NEON_HIGH',
          'modelOrAlias': {'model': 'MODEL_NEON_HIGH'},
          'isRecommended': true,
        },
      ],
    );
    final ctrl = _TestCtrl(backend: backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await flush();

    backend.startedStreams.clear();
    backend.stoppedStreams.clear();

    await ctrl.selectConversation('conv-1');
    await flush();
    expect(
      backend.startedStreams.where((s) => s.streamId == 'agent_state'),
      hasLength(1),
    );

    // Selecting the already-watched conversation again must keep the live stream intact.
    await ctrl.selectConversation('conv-1');
    await flush();
    expect(
      backend.startedStreams.where((s) => s.streamId == 'agent_state'),
      hasLength(1),
    );

    // Switching to a different conversation restarts the stream with the new ID.
    await ctrl.selectConversation('conv-2');
    await flush();
    final agentStarts = backend.startedStreams
        .where((s) => s.streamId == 'agent_state')
        .toList();
    expect(agentStarts, hasLength(2));
    expect(agentStarts.last.body['conversationId'], 'conv-2');

    // If the server closes the stream, re-selecting the same conversation restarts it.
    backend.enqueueEvent(
      const CoreEvent(
        type: 'streamClosed',
        raw: {'streamId': 'agent_state', 'error': 'EOF'},
      ),
    );
    await flush();
    await ctrl.selectConversation('conv-2');
    await flush();
    expect(
      backend.startedStreams.where((s) => s.streamId == 'agent_state'),
      hasLength(3),
    );
  });

  test('support diagnostics reports running Language server version accurately', () async {
    final backend = _DiagnosticsFixBackend();
    final ctrl = _TestCtrl(backend: backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await flush();

    expect(
      extractRunningLanguageServerVersion(const [
        'I0000 main.go:10] Language server version: 2.39.0',
        'I0000 main.go:10] Language server version: 2.43.1',
      ]),
      '2.43.1',
    );

    // When backendVersion is empty, falls back to running log version.
    ctrl.setBackendCurrentVersion('');
    ctrl.pushLog('I1228 main.go:10] Language server version: 2.43.1');
    await flush();
    final fallbackDiag = formatSupportDiagnostics(
      ctrl,
      now: DateTime.utc(2026, 12, 28, 22, 30, 0),
    );
    expect(fallbackDiag, contains('Backend version: 2.43.1'));
    expect(
      RegExp(r'^Language server version:', multiLine: true).hasMatch(fallbackDiag),
      isFalse,
    );

    // When backendVersion differs from logged running version, reports both.
    ctrl.setBackendCurrentVersion('2.43.1');
    ctrl.pushLog('I1228 main.go:10] Language server version: 2.39.0');
    await flush();
    final mismatchDiag = formatSupportDiagnostics(
      ctrl,
      now: DateTime.utc(2026, 12, 28, 22, 30, 0),
    );
    expect(mismatchDiag, contains('Backend version: 2.43.1'));
    expect(mismatchDiag, contains('Language server version: 2.39.0'));

    // When both match, does not print a redundant second line.
    ctrl.pushLog('I1228 main.go:10] Language server version: 2.43.1');
    await flush();
    final matchedDiag = formatSupportDiagnostics(
      ctrl,
      now: DateTime.utc(2026, 12, 28, 22, 30, 0),
    );
    expect(matchedDiag, contains('Backend version: 2.43.1'));
    expect(
      RegExp(r'^Language server version:', multiLine: true).hasMatch(matchedDiag),
      isFalse,
    );
  });
}
