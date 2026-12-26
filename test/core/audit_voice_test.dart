import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/chat/input.dart';
import 'package:agy_client/ui/pages/chat/voice_controls.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/split_chat_pane.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _AuditVoiceController extends HermeticTestController {
  _AuditVoiceController(FakeNativeBackend backend) : super(backend: backend);

  AccountProfile _activeAccount = const AccountProfile(
    id: 'acc-a',
    appDataDir: '/tmp/acc-a',
    label: 'Account A',
  );

  @override
  AccountProfile get activeAccount => _activeAccount;

  @override
  String? activeCascadeId = 'conv-1';

  @override
  String? splitCascadeId = 'split-1';

  @override
  ServerStatus get serverStatus =>
      const ServerStatus(state: 'running', port: 9411);

  @override
  List<ChatStep> splitVisibleSteps = const [];

  Map<(String, String), String> get rawDraftTexts => chatDrafts.draftTexts;

  void switchToAccount(AccountProfile next) {
    _activeAccount = next;
    chatController.resetConversationState();
  }

  void emitVoiceState(Map<String, dynamic> event) {
    voiceController.handleVoiceStateEvent(event);
  }

  void emitVoiceTranscript(Map<String, dynamic> event) {
    voiceController.handleVoiceTranscriptEvent(event);
  }
}

VoiceStatus _readyStatus() => const VoiceStatus(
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

VoiceState _voiceStateWithGeneration({
  required VoicePhase phase,
  String? targetKey,
  int generation = 0,
}) => VoiceState(phase: phase, targetKey: targetKey, generation: generation);

Widget _wrap(Widget child) => MaterialApp(
  theme: buildAgyTheme(
    brightness: Brightness.dark,
    seedColor: const Color(kAgyDefaultSeedArgb),
  ),
  home: MediaQuery(
    data: const MediaQueryData(disableAnimations: true),
    child: Scaffold(body: child),
  ),
);

void main() {
  testWidgets('late transcript after cancel is dropped', (tester) async {
    var gen = 0;
    final backend = FakeNativeBackend(
      supportsEventWakeup: true,
      supportsVoiceInput: true,
      serverState: 'running',
      initialVoiceStatus: _readyStatus(),
    );
    backend.onStartVoice = (targetKey) => _voiceStateWithGeneration(
      phase: VoicePhase.recording,
      targetKey: targetKey,
      generation: ++gen,
    );
    backend.onStopVoice = () => _voiceStateWithGeneration(
      phase: VoicePhase.transcribing,
      targetKey: 'main',
      generation: ++gen,
    );
    backend.onCancelVoice = () => _voiceStateWithGeneration(
      phase: VoicePhase.idle,
      generation: ++gen,
    );

    final ctrl = _AuditVoiceController(backend);
    try {
      await ctrl.initialize();
      await tester.pump();

      final received = <String>[];
      final unregister = ctrl.registerVoiceTranscriptHandler('main', (text) {
        received.add(text);
        return true;
      });
      addTearDown(unregister);

      ctrl.setDraftText('conv-1', 'one');
      ctrl.setDraftText('conv-2', 'two');
      ctrl.activeCascadeId = 'conv-1';

      await ctrl.toggleVoiceInput(targetKey: 'main');
      await ctrl.stopVoiceRecording();
      final transcriptGen = gen;

      // Transcript is already queued before user switches chat and presses Esc.
      backend.enqueueEvents([
        CoreEvent(
          type: 'voiceTranscript',
          raw: {
            'type': 'voiceTranscript',
            'targetKey': 'main',
            'text': 'dictated',
            'generation': transcriptGen,
          },
        ),
      ], wakeup: false);

      ctrl.activeCascadeId = 'conv-2';
      ctrl.cancelVoiceInput();

      // Poll queued events after cancel (including before any new start).
      backend.eventWakeup?.call();
      await tester.pump();

      expect(ctrl.getDraftText('conv-1'), 'one');
      expect(ctrl.getDraftText('conv-2'), 'two');
      expect(received, isEmpty);

      // Even after an idle event arrives, queued transcripts stay dropped until next start.
      ctrl.emitVoiceState({
        'type': 'voiceState',
        'state': _voiceStateWithGeneration(
          phase: VoicePhase.idle,
          generation: gen,
        ).toJson(),
      });
      ctrl.emitVoiceTranscript({
        'type': 'voiceTranscript',
        'targetKey': 'main',
        'text': 'still late',
        'generation': transcriptGen,
      });
      expect(ctrl.getDraftText('conv-1'), 'one');
      expect(ctrl.getDraftText('conv-2'), 'two');
      expect(received, isEmpty);

      // Starting a new recording still drops a stale transcript from the old generation.
      await ctrl.toggleVoiceInput(targetKey: 'main');
      final nextGen = gen;
      ctrl.emitVoiceTranscript({
        'type': 'voiceTranscript',
        'targetKey': 'main',
        'text': 'stale after restart',
        'generation': transcriptGen,
      });
      expect(received, isEmpty);

      // Current generation transcript is accepted.
      ctrl.emitVoiceTranscript({
        'type': 'voiceTranscript',
        'targetKey': 'main',
        'text': 'fresh',
        'generation': nextGen,
      });
      expect(received, ['fresh']);
    } finally {
      ctrl.dispose();
    }
  });

  test('stale idle does not clear the new session target', () async {
    var gen = 0;
    final backend = FakeNativeBackend(
      supportsVoiceInput: true,
      serverState: 'running',
      initialVoiceStatus: _readyStatus(),
    );
    backend.onStartVoice = (targetKey) => _voiceStateWithGeneration(
      phase: VoicePhase.recording,
      targetKey: targetKey,
      generation: ++gen,
    );
    backend.onCancelVoice = () => _voiceStateWithGeneration(
      phase: VoicePhase.idle,
      generation: ++gen,
    );

    final ctrl = _AuditVoiceController(backend);
    addTearDown(ctrl.dispose);

    ctrl.setDraftText('conv-1', 'first');
    ctrl.setDraftText('conv-2', 'second');
    ctrl.activeCascadeId = 'conv-1';

    // Start session 1, cancel, then quickly start session 2 on conv-1.
    await ctrl.toggleVoiceInput(targetKey: 'main');
    ctrl.cancelVoiceInput();
    final staleIdleGen = gen;
    await ctrl.toggleVoiceInput(targetKey: 'main');
    final activeGen = gen;
    expect(ctrl.voiceState.isRecording, isTrue);

    // Delayed idle event from the cancelled session must be ignored.
    ctrl.emitVoiceState({
      'type': 'voiceState',
      'state': _voiceStateWithGeneration(
        phase: VoicePhase.idle,
        generation: staleIdleGen,
      ).toJson(),
    });
    expect(ctrl.voiceState.isRecording, isTrue);

    // Switching chats while session 2 runs keeps its captured draft target (conv-1).
    ctrl.activeCascadeId = 'conv-2';
    ctrl.emitVoiceTranscript({
      'type': 'voiceTranscript',
      'targetKey': 'main',
      'text': 'for first',
      'generation': activeGen,
    });
    expect(ctrl.getDraftText('conv-1'), 'first for first');
    expect(ctrl.getDraftText('conv-2'), 'second');
  });

  test(
    'split transcript after account switch is not written to the new account',
    () async {
      var gen = 0;
      final backend = FakeNativeBackend(
        supportsVoiceInput: true,
        serverState: 'running',
        initialVoiceStatus: _readyStatus(),
      );
      backend.onStartVoice = (targetKey) => _voiceStateWithGeneration(
        phase: VoicePhase.recording,
        targetKey: targetKey,
        generation: ++gen,
      );

      final ctrl = _AuditVoiceController(backend);
      addTearDown(ctrl.dispose);

      final handlerCalls = <String>[];
      final unregister = ctrl.registerVoiceTranscriptHandler('split', (text) {
        handlerCalls.add(text);
        return true;
      });
      addTearDown(unregister);

      ctrl.splitCascadeId = 'split-1';
      ctrl.setDraftText('split-1', 'account A draft', split: true);
      await ctrl.toggleVoiceInput(targetKey: 'split', isSplit: true);
      final recordingGen = gen;

      // Switch to account B (increments conversationAccountRevision). Even if
      // account B opens a split conversation with the same cascadeId, account A's
      // transcript must be dropped rather than written to B or delivered to its handler.
      ctrl.switchToAccount(
        const AccountProfile(
          id: 'acc-b',
          appDataDir: '/tmp/acc-b',
          label: 'Account B',
        ),
      );
      ctrl.splitCascadeId = 'split-1';
      ctrl.setDraftText('split-1', 'account B draft', split: true);

      ctrl.emitVoiceTranscript({
        'type': 'voiceTranscript',
        'targetKey': 'split',
        'text': 'from account A',
        'generation': recordingGen,
      });

      expect(handlerCalls, isEmpty);
      expect(ctrl.rawDraftTexts[('acc-a', 'split/split-1')], 'account A draft');
      expect(ctrl.rawDraftTexts[('acc-b', 'split/split-1')], 'account B draft');
      expect(ctrl.getDraftText('split-1', split: true), 'account B draft');

      // Finish session 1 before starting a fresh session under account B.
      ctrl.emitVoiceState({
        'type': 'voiceState',
        'state': _voiceStateWithGeneration(
          phase: VoicePhase.idle,
          generation: recordingGen,
        ).toJson(),
      });

      // Same-account split conversation switch still writes to the captured split draft.
      ctrl.splitCascadeId = 'split-b1';
      ctrl.setDraftText('split-b1', 'orig', split: true);
      await ctrl.toggleVoiceInput(targetKey: 'split', isSplit: true);
      final sameAccountGen = gen;
      ctrl.splitCascadeId = 'split-b2';
      ctrl.emitVoiceTranscript({
        'type': 'voiceTranscript',
        'targetKey': 'split',
        'text': 'dictated',
        'generation': sameAccountGen,
      });
      expect(ctrl.getDraftText('split-b1', split: true), 'orig dictated');
      expect(ctrl.getDraftText('split-b2', split: true), '');
      expect(handlerCalls, isEmpty);
    },
  );

  testWidgets('transcript does not steal focus from the inspector editor', (
    tester,
  ) async {
    final backend = FakeNativeBackend(
      supportsVoiceInput: true,
      serverState: 'running',
      initialVoiceStatus: _readyStatus(),
    );
    final ctrl = _AuditVoiceController(backend);
    addTearDown(ctrl.dispose);

    final inspectorCtrl = TextEditingController(text: 'code');
    final inspectorFocus = FocusNode();
    addTearDown(inspectorCtrl.dispose);
    addTearDown(inspectorFocus.dispose);

    await tester.pumpWidget(
      _wrap(
        Column(
          children: [
            TextField(
              key: const Key('inspector-editor'),
              controller: inspectorCtrl,
              focusNode: inspectorFocus,
            ),
            SizedBox(
              width: 640,
              child: ChatComposer(
                controller: ctrl,
                isEmptyDraft: false,
                onOpenPlugins: () {},
                onSend: (_, _) async {},
              ),
            ),
            SizedBox(
              width: 420,
              height: 280,
              child: SplitChatPane(controller: ctrl, onOpenFile: (_) {}),
            ),
          ],
        ),
      ),
    );
    await tester.pump();

    final mainField = find.descendant(
      of: find.byType(ChatComposer),
      matching: find.byType(TextField),
    );
    final splitField = find.descendant(
      of: find.byType(SplitChatPane),
      matching: find.byType(TextField),
    );

    // Pre-populate main composer with a non-empty selection and verify insertion
    // appends at selection end without replacing the selected text.
    final mainTextCtrl = tester.widget<TextField>(mainField).controller!;
    mainTextCtrl.value = const TextEditingValue(
      text: 'keep selected text',
      selection: TextSelection(baseOffset: 5, extentOffset: 13),
    );

    // Focus the inspector editor while transcripts arrive for main and split.
    await tester.tap(find.byKey(const Key('inspector-editor')));
    await tester.pump();
    expect(inspectorFocus.hasFocus, isTrue);

    ctrl.emitVoiceTranscript({
      'type': 'voiceTranscript',
      'targetKey': 'main',
      'text': 'voice',
    });
    ctrl.emitVoiceTranscript({
      'type': 'voiceTranscript',
      'targetKey': 'split',
      'text': 'split voice',
    });
    await tester.pump();

    expect(inspectorFocus.hasFocus, isTrue);
    expect(mainTextCtrl.text, 'keep selected voice text');
    expect(
      tester.widget<TextField>(splitField).controller!.text,
      'split voice',
    );

    // When focus is nowhere, transcript focuses the composer.
    inspectorFocus.unfocus();
    await tester.pump();
    expect(inspectorFocus.hasFocus, isFalse);

    ctrl.emitVoiceTranscript({
      'type': 'voiceTranscript',
      'targetKey': 'main',
      'text': 'again',
    });
    await tester.pump();
    expect(tester.widget<TextField>(mainField).focusNode!.hasFocus, isTrue);
  });

  test('insertTranscriptAtSelection inserts at end of non-empty selection', () {
    final ctrl = TextEditingController();
    addTearDown(ctrl.dispose);

    ctrl.value = const TextEditingValue(
      text: 'replace me now',
      selection: TextSelection(baseOffset: 8, extentOffset: 10),
    );
    insertTranscriptAtSelection(ctrl, 'this');
    expect(ctrl.text, 'replace me this now');
    expect(ctrl.selection.baseOffset, 15);

    // Reversed selection also inserts at selection.end.
    ctrl.value = const TextEditingValue(
      text: 'replace me now',
      selection: TextSelection(baseOffset: 10, extentOffset: 8),
    );
    insertTranscriptAtSelection(ctrl, 'that');
    expect(ctrl.text, 'replace me that now');
    expect(ctrl.selection.baseOffset, 15);
  });

  testWidgets(
    'same-batch idle before split transcript after account switch does not leak to new account',
    (tester) async {
      var gen = 0;
      final backend = FakeNativeBackend(
        supportsEventWakeup: true,
        supportsVoiceInput: true,
        serverState: 'running',
        initialVoiceStatus: _readyStatus(),
      );
      backend.onStartVoice = (targetKey) => _voiceStateWithGeneration(
        phase: VoicePhase.recording,
        targetKey: targetKey,
        generation: ++gen,
      );
      backend.onStopVoice = () => _voiceStateWithGeneration(
        phase: VoicePhase.transcribing,
        targetKey: 'split',
        generation: ++gen,
      );

      final ctrl = _AuditVoiceController(backend);
      try {
        await ctrl.initialize();
        await tester.pump();

        final handlerCalls = <String>[];
        final unregister = ctrl.registerVoiceTranscriptHandler('split', (text) {
          handlerCalls.add(text);
          return true;
        });
        addTearDown(unregister);

        ctrl.splitCascadeId = 'split-1';
        ctrl.setDraftText('split-1', 'account A draft', split: true);
        await ctrl.toggleVoiceInput(targetKey: 'split', isSplit: true);
        await ctrl.stopVoiceRecording();
        final transcriptGen = gen;

        ctrl.switchToAccount(
          const AccountProfile(
            id: 'acc-b',
            appDataDir: '/tmp/acc-b',
            label: 'Account B',
          ),
        );
        ctrl.splitCascadeId = 'split-1';
        ctrl.setDraftText('split-1', 'account B draft', split: true);

        backend.enqueueEvents([
          CoreEvent(
            type: 'voiceState',
            raw: {
              'type': 'voiceState',
              'state': _voiceStateWithGeneration(
                phase: VoicePhase.idle,
                generation: transcriptGen,
              ).toJson(),
            },
          ),
          CoreEvent(
            type: 'voiceTranscript',
            raw: {
              'type': 'voiceTranscript',
              'targetKey': 'split',
              'text': 'from account A',
              'generation': transcriptGen,
            },
          ),
        ], wakeup: false);
        backend.eventWakeup?.call();
        await tester.pump();

        expect(handlerCalls, isEmpty);
        expect(ctrl.rawDraftTexts[('acc-a', 'split/split-1')], 'account A draft');
        expect(ctrl.rawDraftTexts[('acc-b', 'split/split-1')], 'account B draft');
        expect(ctrl.getDraftText('split-1', split: true), 'account B draft');
      } finally {
        ctrl.dispose();
      }
    },
  );

  testWidgets(
    'same-batch idle before main transcript after conversation switch routes to captured draft',
    (tester) async {
      var gen = 0;
      final backend = FakeNativeBackend(
        supportsEventWakeup: true,
        supportsVoiceInput: true,
        serverState: 'running',
        initialVoiceStatus: _readyStatus(),
      );
      backend.onStartVoice = (targetKey) => _voiceStateWithGeneration(
        phase: VoicePhase.recording,
        targetKey: targetKey,
        generation: ++gen,
      );
      backend.onStopVoice = () => _voiceStateWithGeneration(
        phase: VoicePhase.transcribing,
        targetKey: 'main',
        generation: ++gen,
      );

      final ctrl = _AuditVoiceController(backend);
      try {
        await ctrl.initialize();
        await tester.pump();

        final handlerCalls = <String>[];
        final unregister = ctrl.registerVoiceTranscriptHandler('main', (text) {
          handlerCalls.add(text);
          return true;
        });
        addTearDown(unregister);

        ctrl.activeCascadeId = 'conv-1';
        ctrl.setDraftText('conv-1', 'first');
        ctrl.setDraftText('conv-2', 'second');
        await ctrl.toggleVoiceInput(targetKey: 'main');
        await ctrl.stopVoiceRecording();
        final transcriptGen = gen;

        ctrl.activeCascadeId = 'conv-2';

        backend.enqueueEvents([
          CoreEvent(
            type: 'voiceState',
            raw: {
              'type': 'voiceState',
              'state': _voiceStateWithGeneration(
                phase: VoicePhase.idle,
                generation: transcriptGen,
              ).toJson(),
            },
          ),
          CoreEvent(
            type: 'voiceTranscript',
            raw: {
              'type': 'voiceTranscript',
              'targetKey': 'main',
              'text': 'dictated for first',
              'generation': transcriptGen,
            },
          ),
        ], wakeup: false);
        backend.eventWakeup?.call();
        await tester.pump();

        expect(handlerCalls, isEmpty);
        expect(ctrl.getDraftText('conv-1'), 'first dictated for first');
        expect(ctrl.getDraftText('conv-2'), 'second');
      } finally {
        ctrl.dispose();
      }
    },
  );

  test('stale started generation does not overwrite current voice state', () async {
    var gen = 0;
    final backend = FakeNativeBackend(
      supportsVoiceInput: true,
      serverState: 'running',
      initialVoiceStatus: _readyStatus(),
    );
    backend.onStartVoice = (targetKey) => _voiceStateWithGeneration(
      phase: VoicePhase.recording,
      targetKey: targetKey,
      generation: ++gen,
    );
    backend.onCancelVoice = () => _voiceStateWithGeneration(
      phase: VoicePhase.idle,
      generation: ++gen,
    );

    final ctrl = _AuditVoiceController(backend);
    addTearDown(ctrl.dispose);

    await ctrl.toggleVoiceInput(targetKey: 'main');
    ctrl.cancelVoiceInput();
    expect(ctrl.voiceState.isIdle, isTrue);
    expect(ctrl.voiceState.generation, 2);

    // Simulate a stale start response carrying an older generation than current.
    backend.onStartVoice = (targetKey) => _voiceStateWithGeneration(
      phase: VoicePhase.recording,
      targetKey: targetKey,
      generation: 1,
    );
    await ctrl.toggleVoiceInput(targetKey: 'main');
    expect(ctrl.voiceState.isIdle, isTrue);
    expect(ctrl.voiceState.generation, 2);

    // Transcript from the stale session stays dropped as well.
    final handlerCalls = <String>[];
    final unregister = ctrl.registerVoiceTranscriptHandler('main', (text) {
      handlerCalls.add(text);
      return true;
    });
    addTearDown(unregister);
    ctrl.emitVoiceTranscript({
      'type': 'voiceTranscript',
      'targetKey': 'main',
      'text': 'stale',
      'generation': 1,
    });
    expect(handlerCalls, isEmpty);
  });
}
