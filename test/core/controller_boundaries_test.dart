import 'package:agy_client/core/agy_controller.dart';
import 'package:agy_client/core/agy_ffi.dart';
import 'package:flutter_test/flutter_test.dart';

class _Controller extends AgyController {
  _Controller() : super(backend: MockAgyCoreBackend());

  final calls = <String>[];

  @override
  Future<void> respondToInteraction({
    required int stepIndex,
    required Map<String, dynamic> interactionPayload,
    String? cascadeId,
  }) async {
    calls.add('$cascadeId/$stepIndex');
  }
}

void main() {
  test('draft changes notify only their pane and shared chat observers', () {
    final controller = _Controller();
    addTearDown(controller.dispose);
    final events = <String>[];
    controller.mainConversationChanges.addListener(() => events.add('main'));
    controller.splitConversationChanges.addListener(() => events.add('split'));
    controller.conversationChanges.addListener(() => events.add('chat'));
    controller.shellChanges.addListener(() => events.add('shell'));
    controller.terminalChanges.addListener(() => events.add('terminal'));

    controller.setDraftText('id', 'main');
    controller.setDraftText('id', 'main');
    expect(events, unorderedEquals(['main', 'chat']));
    events.clear();
    controller.setDraftText('id', 'split', split: true);
    expect(events, unorderedEquals(['split', 'chat']));
    expect(controller.getDraftText('id'), 'main');
    expect(controller.getDraftText('id', split: true), 'split');
  });

  test('late snippets cannot restore a cleared draft', () {
    final controller = _Controller();
    addTearDown(controller.dispose);
    controller.setDraftText(null, 'before');
    final target = controller.captureChatDraft();
    controller.clearDraft(null);
    expect(controller.appendToChatDraft('late', target: target), isFalse);
    expect(controller.getDraftText(null), isEmpty);
  });

  test(
    'chat actions dispatch through the overridable interaction method',
    () async {
      final controller = _Controller();
      addTearDown(controller.dispose);
      await controller.submitAskQuestion(5, [], cascadeId: 'conversation');
      expect(controller.calls, ['conversation/5']);
    },
  );
}
