import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:flutter_test/flutter_test.dart';
import '../helpers/test_controller.dart';

class _Controller extends HermeticTestController {
  _Controller() : super(backend: MockAgyCoreBackend());

  final calls = <String>[];

  @override
  void updateClientSettings(ClientSettings next) {
    calls.add('settings/${next.plannerMode}');
  }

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
  test(
    'planner changes use the settings override and notify the main pane',
    () {
      final controller = _Controller();
      addTearDown(controller.dispose);
      controller.mainConversationChanges.addListener(
        () => controller.calls.add('main'),
      );
      controller.conversationChanges.addListener(
        () => controller.calls.add('chat'),
      );
      controller.splitConversationChanges.addListener(
        () => controller.calls.add('split'),
      );
      controller.shellChanges.addListener(() => controller.calls.add('shell'));
      controller.addListener(() => controller.calls.add('all'));

      controller.setPlannerMode('invalid');
      expect(controller.calls, isEmpty);
      controller.setPlannerMode('fast');
      expect(controller.calls, ['settings/fast', 'main', 'chat']);
    },
  );

  test('draft changes notify only draft listeners and keep panes isolated', () {
    final controller = _Controller();
    addTearDown(controller.dispose);
    final events = <String>[];
    controller.draftChanges.addListener(() => events.add('draft'));
    controller.mainConversationChanges.addListener(() => events.add('main'));
    controller.splitConversationChanges.addListener(() => events.add('split'));
    controller.conversationChanges.addListener(() => events.add('chat'));
    controller.shellChanges.addListener(() => events.add('shell'));
    controller.terminalChanges.addListener(() => events.add('terminal'));

    controller.setDraftText('id', 'main');
    controller.setDraftText('id', 'main');
    expect(events, ['draft']);
    events.clear();
    controller.setDraftText('id', 'split', split: true);
    expect(events, ['draft']);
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
