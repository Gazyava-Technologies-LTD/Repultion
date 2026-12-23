import 'dart:async';

import 'package:agy_client/core/models.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

const _projectA = ProjectItem(id: 'project-a', name: 'Project A');
const _projectB = ProjectItem(id: 'project-b', name: 'Project B');

const _attachmentOne = PendingAttachment(
  name: 'one.txt',
  mimeType: 'text/plain',
  base64Data: 'b25l',
  filePath: '/tmp/one.txt',
);

const _attachmentTwo = PendingAttachment(
  name: 'two.txt',
  mimeType: 'text/plain',
  base64Data: 'dHdv',
  filePath: '/tmp/two.txt',
);

PendingAttachment _copyOfOne() => const PendingAttachment(
  name: 'one.txt',
  mimeType: 'text/plain',
  base64Data: 'b25l',
  filePath: '/tmp/one.txt',
);

VoiceStatus _readyVoiceStatus() => const VoiceStatus(
  runtimeInstalled: true,
  runtimeVersion: 'v2.0.4',
  activeModelId: 'giga-am-v4-ru-en',
  activeModelInstalled: true,
  models: [
    VoiceModelInfo(
      id: 'giga-am-v4-ru-en',
      displayName: 'GigaAM v4 RU/EN',
      description: 'Offline Russian and English model',
      kind: 'nemo_transducer',
      sizeBytes: 166999918,
      installed: true,
      isDefault: true,
    ),
  ],
  devices: [
    VoiceInputDevice(id: 'mic-1', name: 'Built-in Mic', isDefault: true),
  ],
);

class _DraftAuditController extends HermeticTestController {
  _DraftAuditController(_DraftAuditBackend backend) : super(backend: backend);

  String? draftAtSelect;

  void moveDraftKeys((String, String) from, (String, String) to) {
    chatDrafts.moveDraft(from, to);
  }

  Map<(String, String), String> get rawDraftTexts => chatDrafts.draftTexts;

  Map<(String, String), List<PendingAttachment>> get rawDraftAttachments =>
      chatDrafts.draftAttachments;

  void emitVoiceTranscript(String text, {String targetKey = 'main'}) {
    voiceController.handleVoiceTranscriptEvent({
      'targetKey': targetKey,
      'text': text,
    });
  }

  void emitVoiceIdle() {
    voiceController.handleVoiceStateEvent({
      'type': 'voiceState',
      'state': const VoiceState(phase: VoicePhase.idle).toJson(),
    });
  }

  void forceActiveCascadeId(String? cascadeId) {
    conversationState.activeCascadeId = cascadeId;
  }

  @override
  Future<void> selectConversation(String cascadeId) {
    draftAtSelect = getDraftText(cascadeId);
    return super.selectConversation(cascadeId);
  }
}

class _DraftAuditBackend extends FakeNativeBackend {
  _DraftAuditBackend({
    super.supportsVoiceInput,
    VoiceStatus? initialVoiceStatus,
  }) : super(
         nativeLoaded: false,
         serverState: 'running',
         initialVoiceStatus: initialVoiceStatus ?? const VoiceStatus(),
         initialSettings: const ClientSettings(autoStartServer: false),
       );

  final List<CoreEvent> _events = [];
  Completer<void>? startCascadeGate;
  final Completer<void> startCascadeRequested = Completer<void>();
  String nextCascadeId = 'new-1';
  int startCascadeCount = 0;

  void releaseStartCascade({String? cascadeId}) {
    if (cascadeId != null) nextCascadeId = cascadeId;
    final gate = startCascadeGate;
    if (gate != null && !gate.isCompleted) {
      gate.complete();
    }
  }

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    if (method == 'StartCascade') {
      startCascadeCount++;
      final gate = startCascadeGate;
      final id = nextCascadeId;
      if (!startCascadeRequested.isCompleted) {
        startCascadeRequested.complete();
      }
      if (gate != null && !gate.isCompleted) {
        unawaited(
          gate.future.then((_) {
            _events.add(
              CoreEvent(
                type: 'rpcResult',
                raw: {
                  'requestId': requestId,
                  'ok': true,
                  'data': {'cascadeId': id},
                },
              ),
            );
          }),
        );
        return;
      }
      _events.add(
        CoreEvent(
          type: 'rpcResult',
          raw: {
            'requestId': requestId,
            'ok': true,
            'data': {'cascadeId': id},
          },
        ),
      );
      return;
    }
    _events.add(
      CoreEvent(
        type: 'rpcResult',
        raw: {
          'requestId': requestId,
          'ok': true,
          'data': switch (method) {
            'GetAllCascadeTrajectories' => {
              'trajectorySummaries': <String, dynamic>{},
            },
            'GetCascadeTrajectorySteps' => {'steps': <dynamic>[]},
            _ => <String, dynamic>{},
          },
        },
      ),
    );
  }

  @override
  List<CoreEvent> pollEvents() {
    final events = List<CoreEvent>.of(_events);
    _events.clear();
    return events;
  }
}

Future<void> _pumpEvents(WidgetTester tester, {int ticks = 8}) async {
  for (var i = 0; i < ticks; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  test('picking a project keeps the new-draft text', () {
    final ctrl = _DraftAuditController(_DraftAuditBackend());
    addTearDown(ctrl.dispose);

    ctrl.setDraftText(null, 'draft before project');
    ctrl.setDraftAttachments(null, [_attachmentOne]);

    ctrl.setDraftProject(_projectA);
    expect(ctrl.getDraftText(null), 'draft before project');
    expect(ctrl.getDraftAttachments(null), [_attachmentOne]);
    expect(ctrl.rawDraftTexts[('default', 'new/')], isNull);
    expect(ctrl.rawDraftAttachments[('default', 'new/')], isNull);

    // Moving into a project that already holds a draft merges text and deduplicates attachments in order.
    ctrl.rawDraftTexts[('default', 'new/project-b')] = 'existing b';
    ctrl.rawDraftAttachments[('default', 'new/project-b')] = [
      _attachmentTwo,
      _copyOfOne(),
    ];
    ctrl.setDraftProject(_projectB);
    expect(ctrl.getDraftText(null), 'existing b\ndraft before project');
    final merged = ctrl.getDraftAttachments(null);
    expect(merged.map((a) => a.name).toList(), ['two.txt', 'one.txt']);
    expect(ctrl.rawDraftTexts[('default', 'new/project-a')], isNull);
    expect(ctrl.rawDraftAttachments[('default', 'new/project-a')], isNull);
  });

  test(
    'startNewDraft with preserveDraft keeps text and attachments when project changes',
    () {
      final ctrl = _DraftAuditController(_DraftAuditBackend());
      addTearDown(ctrl.dispose);

      ctrl.startNewDraft(project: _projectA, preserveDraft: true);
      ctrl.setDraftText(null, 'keep me');
      ctrl.setDraftAttachments(null, [_attachmentOne]);

      ctrl.startNewDraft(project: _projectB, preserveDraft: true);
      expect(ctrl.getDraftText(null), 'keep me');
      expect(ctrl.getDraftAttachments(null), [_attachmentOne]);
      expect(ctrl.rawDraftTexts[('default', 'new/project-a')], isNull);
      expect(ctrl.rawDraftAttachments[('default', 'new/project-a')], isNull);

      // Without preserveDraft, the old project draft is not moved.
      ctrl.startNewDraft(project: _projectA, preserveDraft: false);
      expect(ctrl.getDraftText(null), isEmpty);
      expect(ctrl.getDraftAttachments(null), isEmpty);
      expect(ctrl.rawDraftTexts[('default', 'new/project-b')], 'keep me');
    },
  );

  testWidgets(
    'text typed while the conversation is being created moves to it',
    (tester) async {
      final backend = _DraftAuditBackend()
        ..startCascadeGate = Completer<void>();
      final ctrl = _DraftAuditController(backend);
      try {
        await ctrl.initialize();
        ctrl.setDraftProject(_projectA);
        final sendFuture = ctrl.sendMessage('first message');
        await _pumpEvents(tester, ticks: 4);
        await backend.startCascadeRequested.future.timeout(
          const Duration(seconds: 10),
        );

        ctrl.setDraftText(null, 'second thought');
        ctrl.setDraftAttachments(null, [_attachmentTwo]);
        backend.releaseStartCascade(cascadeId: 'new-1');
        await _pumpEvents(tester, ticks: 12);
        await sendFuture;

        expect(ctrl.draftAtSelect, 'second thought');
        expect(ctrl.getDraftText('new-1'), 'second thought');
        expect(ctrl.getDraftAttachments('new-1'), [_attachmentTwo]);
        expect(ctrl.rawDraftTexts[('default', 'new/project-a')], isNull);
        expect(ctrl.rawDraftAttachments[('default', 'new/project-a')], isNull);
      } finally {
        ctrl.dispose();
      }
    },
  );

  testWidgets(
    'text typed after newDraftRevision changed is not moved into the created conversation',
    (tester) async {
      final backend = _DraftAuditBackend()
        ..startCascadeGate = Completer<void>();
      final ctrl = _DraftAuditController(backend);
      try {
        await ctrl.initialize();
        ctrl.setDraftProject(_projectA);
        final sendFuture = ctrl.sendMessage('first message');
        await _pumpEvents(tester, ticks: 4);
        await backend.startCascadeRequested.future.timeout(
          const Duration(seconds: 10),
        );

        ctrl.startNewDraft(project: _projectA);
        ctrl.setDraftText(null, 'different draft');
        backend.releaseStartCascade(cascadeId: 'new-1');
        await _pumpEvents(tester, ticks: 12);
        await sendFuture;

        expect(ctrl.getDraftText('new-1'), isEmpty);
        expect(ctrl.getDraftText(null), 'different draft');
      } finally {
        ctrl.dispose();
      }
    },
  );

  testWidgets(
    'voice transcript after sending from new draft lands in the new conversation',
    (tester) async {
      final backend = _DraftAuditBackend(
        supportsVoiceInput: true,
        initialVoiceStatus: _readyVoiceStatus(),
      );
      final ctrl = _DraftAuditController(backend);
      try {
        await ctrl.initialize();
        ctrl.setDraftProject(_projectA);
        await ctrl.toggleVoiceInput(targetKey: 'main');
        ctrl.clearDraft(null);
        final sendFuture = ctrl.sendMessage('first voice prompt');
        await _pumpEvents(tester, ticks: 12);
        await sendFuture;

        expect(ctrl.activeCascadeId, 'new-1');
        ctrl.emitVoiceTranscript('late transcript');
        ctrl.emitVoiceIdle();

        expect(ctrl.getDraftText('new-1'), 'late transcript');
        expect(ctrl.inAppNotice, isNull);
        expect(ctrl.rawDraftTexts[('default', 'new/project-a')], isNull);

        // Stale draft without a created conversation falls back to current draft with notice.
        ctrl.forceActiveCascadeId('conv-1');
        await ctrl.toggleVoiceInput(targetKey: 'main');
        ctrl.clearDraft('conv-1');
        ctrl.forceActiveCascadeId('conv-2');
        ctrl.emitVoiceTranscript('fallback transcript');
        ctrl.emitVoiceIdle();

        expect(ctrl.getDraftText('conv-2'), 'fallback transcript');
        expect(ctrl.inAppNotice, 'Voice text added to the current draft');
      } finally {
        ctrl.dispose();
      }
    },
  );

  testWidgets(
    'voice transcript after sending from new draft without clearDraft lands in the new conversation',
    (tester) async {
      final backend = _DraftAuditBackend(
        supportsVoiceInput: true,
        initialVoiceStatus: _readyVoiceStatus(),
      );
      final ctrl = _DraftAuditController(backend);
      try {
        await ctrl.initialize();
        ctrl.setDraftProject(_projectA);
        await ctrl.toggleVoiceInput(targetKey: 'main');
        final sendFuture = ctrl.sendMessage('sent directly');
        await _pumpEvents(tester, ticks: 12);
        await sendFuture;

        expect(ctrl.activeCascadeId, 'new-1');
        ctrl.emitVoiceTranscript('direct voice');
        ctrl.emitVoiceIdle();

        expect(ctrl.getDraftText('new-1'), 'direct voice');
        expect(ctrl.inAppNotice, isNull);
      } finally {
        ctrl.dispose();
      }
    },
  );

  test('draft keystroke notifies only draft listeners', () {
    final ctrl = _DraftAuditController(_DraftAuditBackend());
    addTearDown(ctrl.dispose);

    var draftTicks = 0;
    var conversationTicks = 0;
    var mainTicks = 0;
    var splitTicks = 0;
    var shellTicks = 0;
    var rootTicks = 0;

    ctrl.draftChanges.addListener(() => draftTicks++);
    ctrl.conversationChanges.addListener(() => conversationTicks++);
    ctrl.mainConversationChanges.addListener(() => mainTicks++);
    ctrl.splitConversationChanges.addListener(() => splitTicks++);
    ctrl.shellChanges.addListener(() => shellTicks++);
    ctrl.addListener(() => rootTicks++);

    ctrl.setDraftText(null, 'a');
    ctrl.setDraftText('c1', 'b');
    ctrl.setDraftText('c1', 'c', split: true);
    ctrl.setDraftAttachments(null, [_attachmentOne]);
    ctrl.moveDraftKeys(('default', 'new/'), ('default', 'chat/c2'));

    expect(draftTicks, 5);
    expect(conversationTicks, 0);
    expect(mainTicks, 0);
    expect(splitTicks, 0);
    expect(shellTicks, 0);
    expect(rootTicks, 0);
  });
}
