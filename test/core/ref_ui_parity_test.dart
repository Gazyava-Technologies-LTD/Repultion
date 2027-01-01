import 'dart:async';

import 'package:agy_client/core/models.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _ParityBackend extends FakeNativeBackend {
  _ParityBackend() : super(serverState: 'running');

  final List<(String method, Map<String, dynamic> body)> rpcCalls = [];
  final List<(String streamId, String method, Map<String, dynamic> body)>
  streamCalls = [];
  final Map<String, Map<String, dynamic>> rpcDataByMethod = {};
  final Map<String, String> rpcErrorByMethod = {};

  @override
  void startStream(
    String streamId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    streamCalls.add((streamId, method, Map<String, dynamic>.from(body)));
    super.startStream(streamId, service, method, body);
  }

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    rpcCalls.add((method, Map<String, dynamic>.from(body)));
    final err = rpcErrorByMethod[method];
    final data = rpcDataByMethod[method] ?? const <String, dynamic>{};
    scheduleMicrotask(() {
      enqueueEvent(
        CoreEvent(
          type: 'rpcResult',
          raw: {
            'requestId': requestId,
            'ok': err == null,
            if (err == null) 'data': data,
            'error': ?err,
          },
        ),
      );
    });
  }
}

void main() {
  test('GetRevertPreview returns parsed file previews and handles errors cleanly', () async {
    final backend = _ParityBackend()
      ..rpcDataByMethod['GetRevertPreview'] = {
        'codeEditPreviews': [
          {
            'fileUri': 'file:///workspace/lib/main.dart',
            'actionType': 'CODE_REVERT_ACTION_TYPE_MODIFY',
          },
          {
            'fileUri': 'file:///workspace/lib/new_file.dart',
            'actionType': 'CODE_REVERT_ACTION_TYPE_DELETE',
          },
        ],
      };
    final ctrl = HermeticTestController(backend: backend);
    addTearDown(ctrl.dispose);

    await ctrl.initialize();
    await ctrl.selectConversation('conv-1');

    backend.rpcCalls.clear();
    final previews = await ctrl.getRevertPreview(4);
    expect(previews, hasLength(2));
    expect(previews.first.displayName, 'main.dart');
    expect(previews.last.actionType, 'CODE_REVERT_ACTION_TYPE_DELETE');
    final call = backend.rpcCalls.firstWhere((c) => c.$1 == 'GetRevertPreview');
    expect(call.$2['cascadeId'], 'conv-1');
    expect(call.$2['stepIndex'], 4);
  });

  test('ForceStopCascadeTree stops subagent tree and falls back on unimplemented', () async {
    final backend = _ParityBackend()
      ..rpcDataByMethod['ForceStopCascadeTree'] = {
        'stoppedConversationIds': ['conv-1', 'sub-1', 'sub-2'],
      };
    final ctrl = HermeticTestController(backend: backend);
    addTearDown(ctrl.dispose);

    await ctrl.initialize();
    await ctrl.selectConversation('conv-1');

    backend.rpcCalls.clear();
    final stopped = await ctrl.forceStopCascadeTree();
    expect(stopped, ['conv-1', 'sub-1', 'sub-2']);
    final treeCall =
        backend.rpcCalls.firstWhere((c) => c.$1 == 'ForceStopCascadeTree');
    expect(treeCall.$2['conversationId'], 'conv-1');

    // Fallback to CancelCascadeInvocation when server returns unimplemented.
    backend.rpcErrorByMethod['ForceStopCascadeTree'] = 'unimplemented';
    backend.rpcCalls.clear();
    final fallbackStopped = await ctrl.forceStopCascadeTree();
    expect(fallbackStopped, ['conv-1']);
    expect(
      backend.rpcCalls.any((c) => c.$1 == 'CancelCascadeInvocation'),
      isTrue,
    );
  });
}
