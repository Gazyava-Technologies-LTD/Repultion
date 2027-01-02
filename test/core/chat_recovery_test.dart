import 'dart:async';
import 'dart:io';

import 'package:agy_client/core/agy_controller.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/main.dart';
import 'package:agy_client/ui/pages/chat_page.dart';
import 'package:agy_client/ui/widgets/composer_popovers.dart';
import 'package:agy_client/ui/widgets/split_chat_pane.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

const attachment = PendingAttachment(
  name: 'note.txt',
  mimeType: 'text/plain',
  base64Data: 'bm90ZQ==',
);

Map<String, dynamic> response(String text) => {
  'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
  'status': 'CORTEX_STEP_STATUS_DONE',
  'plannerResponse': {'response': text},
};

Map<String, dynamic> userStep(String text) => {
  'type': 'CORTEX_STEP_TYPE_USER_INPUT',
  'status': 'CORTEX_STEP_STATUS_DONE',
  'userInput': {
    'items': [
      {'text': text},
    ],
  },
};

void main() {
  testWidgets(
    'a side question retains its own target while another split opens',
    (tester) async {
      final backend = _AuditBackend();
      final controller = createHermeticController(backend: backend);
      await controller.initialize();
      try {
        final original = backend.hold('GetCascadeTrajectorySteps', 'side');
        final asking = controller.askSideQuestion('private side question');
        await pump(tester);
        expect(controller.splitCascadeId, 'side');
        final opening = controller.openSplitConversation('existing');
        await pump(tester);
        await opening;
        original.finish(
          data: {
            'steps': [response('existing step in side')],
          },
        );
        await pump(tester);
        await asking;
        expect(backend.sent.single['cascadeId'], 'side');
      } finally {
        controller.dispose();
      }
    },
  );

  testWidgets(
    'a late initial hydration does not roll back an already delivered stream step',
    (tester) async {
      final backend = _AuditBackend();
      final controller = createHermeticController(backend: backend);
      await controller.initialize();
      try {
        final snapshot = backend.hold('GetCascadeTrajectorySteps', 'a');
        final opening = controller.selectConversation('a');
        backend.runUpdate('a', {
          'mainTrajectoryUpdate': {
            'stepsUpdate': {
              'indices': [0],
              'steps': [response('finished answer')],
            },
          },
        });
        await pump(tester);
        expect(controller.activeSteps.single.text, 'finished answer');
        snapshot.finish(
          data: {
            'steps': [response('partial answer')],
          },
        );
        await pump(tester);
        await opening;
        expect(controller.activeSteps.single.text, 'finished answer');
      } finally {
        controller.dispose();
      }
    },
  );

  testWidgets('an empty queue preserves the last send barrier', (tester) async {
    final backend = _AuditBackend();
    final controller = createHermeticController(backend: backend);
    await controller.initialize();
    try {
      await open(tester, controller, 'a');
      void status(String state) =>
          backend.runUpdate('a', {'status': 'CASCADE_RUN_STATUS_$state'});

      status('RUNNING');
      await pump(tester);
      await controller.sendMessage('first queued message');
      status('IDLE');
      await pump(tester);
      expect(backend.sent, hasLength(1));
      expect(controller.queuedMessages, isEmpty);

      await controller.sendMessage('second queued message');
      expect(controller.queuedMessages.single.text, 'second queued message');
      status('IDLE');
      await pump(tester);
      expect(backend.sent, hasLength(1));

      status('RUNNING');
      await pump(tester);
      status('IDLE');
      await pump(tester);
      expect(backend.sent, hasLength(2));
    } finally {
      controller.dispose();
    }
  });

  testWidgets('a fullyIdle-only update restores foreground sends', (
    tester,
  ) async {
    final backend = _AuditBackend();
    final controller = createHermeticController(backend: backend);
    await controller.initialize();
    try {
      await open(tester, controller, 'a');
      backend.runUpdate('a', {'status': 'CASCADE_RUN_STATUS_RUNNING'});
      await pump(tester);
      backend.runUpdate('a', {
        'mainTrajectoryUpdate': {'fullyIdle': true},
      });
      await pump(tester);
      final sending = controller.sendMessage('after idle');
      await pump(tester);
      await sending;
      expect(backend.sent, hasLength(1));
    } finally {
      controller.dispose();
    }
  });

  testWidgets(
    'a pending first send does not take selection back from another chat',
    (tester) async {
      final backend = _AuditBackend();
      final controller = createHermeticController(backend: backend);
      await controller.initialize();
      try {
        final creating = backend.hold('StartCascade');
        final sending = controller.sendMessage('first message');
        await open(tester, controller, 'existing');
        creating.finish(data: {'cascadeId': 'created'});
        await pump(tester, rounds: 12);
        await sending;
        expect(backend.sent.single['cascadeId'], 'created');
        expect(controller.activeCascadeId, 'existing');
      } finally {
        controller.dispose();
      }
    },
  );

  testWidgets('an RPC rejection preserves the message and media for recovery', (
    tester,
  ) async {
    final backend = _AuditBackend();
    final controller = createHermeticController(backend: backend);
    try {
      await controller.initialize();
      await open(tester, controller, 'a');
      controller.setDraftAttachments('a', [attachment]);
      await mount(tester, controller);
      final editor = find
          .descendant(
            of: find.byType(ChatPage),
            matching: find.byType(EditableText),
          )
          .last;
      await tester.enterText(editor, 'recover me');
      await tester.pump();
      final rejection = backend.hold('SendUserCascadeMessage', 'a');
      await tester.tap(find.byKey(const ValueKey('btn_send')));
      await pump(tester);
      expect(backend.sent.single['media'], [attachment.toMediaJson()]);
      rejection.finish(ok: false);
      await pump(tester);
      expect(controller.lastError, contains('test rejection'));
      expect(
        controller.activeSteps.where(
          (step) => step.kind == ChatStepKind.userInput,
        ),
        isEmpty,
      );
      expect(controller.queuedMessages, isEmpty);
      expect(
        (
          controller.getDraftText('a'),
          controller.getDraftAttachments('a').length,
        ),
        ('recover me', 1),
      );
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      controller.dispose();
    }
  });

  testWidgets(
    'picked files stay private to the draft that opened their picker',
    (tester) async {
      final backend = _AuditBackend();
      final controller = _AttachmentController(backend);
      final oldPicker = FilePickerPlatform.instance;
      final picker = _DelayedPicker();
      final directory = Directory.systemTemp.createTempSync(
        'agy-chat-audit-fixture-',
      );
      final file = File('${directory.path}/only-in-a.txt')
        ..writeAsStringSync('private A bytes');
      FilePickerPlatform.instance = picker;
      try {
        await controller.initialize();
        await open(tester, controller, 'a');
        await mount(tester, controller);
        await tester.runAsync(() async {
          tester
              .widget<AddContextButton>(find.byType(AddContextButton))
              .onPickFiles();
          expect(picker.started.isCompleted, isTrue);
        });
        await open(tester, controller, 'b');
        await tester.runAsync(() async {
          controller.added = Completer<void>();
          picker.result.complete([_PickedFile(file.uri)]);
          await controller.added!.future.timeout(const Duration(seconds: 5));
        });
        await tester.pump();
        final filesInB = controller
            .getDraftAttachments('b')
            .map((file) => file.name)
            .toList();
        final editor = find
            .descendant(
              of: find.byType(ChatPage),
              matching: find.byType(EditableText),
            )
            .last;
        await tester.enterText(editor, 'message in B');
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('btn_send')));
        await pump(tester);
        expect(backend.sent.single['cascadeId'], 'b');
        expect(filesInB, isEmpty);
        expect(backend.sent.single['media'], isNull);
        expect(controller.getDraftAttachments('a').map((file) => file.name), [
          'only-in-a.txt',
        ]);
      } finally {
        FilePickerPlatform.instance = oldPicker;
        directory.deleteSync(recursive: true);
        await tester.pumpWidget(const SizedBox.shrink());
        controller.dispose();
      }
    },
  );

  test(
    'external draft additions stay with the chat that created the target',
    () {
      final controller = _SelectingController(_AuditBackend());
      addTearDown(controller.dispose);
      final target = controller.captureChatDraft();
      controller.selected = 'b';
      controller.appendToChatDraft('comment for A', target: target);
      controller.appendToChatDraft('quote for B');
      expect(controller.getDraftText('a'), 'comment for A');
      expect(controller.getDraftText('b'), 'quote for B');
      expect(controller.getDraftText(null), isEmpty);
    },
  );

  test('unsent drafts move with preserveDraft and survive many open chats', () {
    final controller = createHermeticController(backend: _AuditBackend());
    addTearDown(controller.dispose);
    const first = ProjectItem(id: 'project-a', name: 'Project A');
    const second = ProjectItem(id: 'project-b', name: 'Project B');
    controller.startNewDraft(project: first, preserveDraft: true);
    controller.setDraftText(null, 'unsent first chat');
    controller.setDraftAttachments(null, [attachment]);
    controller.startNewDraft(preserveDraft: true);
    expect(controller.getDraftText(null), 'unsent first chat');
    for (var i = 0; i < 15; i++) {
      controller.setDraftText('chat-$i', 'draft $i');
      controller.setDraftAttachments('chat-$i', [attachment]);
    }
    controller.startNewDraft(project: second, preserveDraft: true);
    expect(controller.getDraftText(null), 'unsent first chat');
    expect(controller.getDraftAttachments(null), [attachment]);
    controller.startNewDraft(project: first, preserveDraft: true);
    expect(controller.getDraftText(null), 'unsent first chat');
    expect(controller.getDraftAttachments(null), [attachment]);
    controller.startNewDraft(project: second);
    expect(controller.getDraftText(null), isEmpty);
    expect(controller.getDraftAttachments(null), isEmpty);
    controller.startNewDraft(project: first, preserveDraft: true);
    expect(controller.getDraftText(null), 'unsent first chat');
    expect(controller.getDraftAttachments(null), [attachment]);
    expect(controller.getDraftText('chat-0'), 'draft 0');
    expect(controller.getDraftAttachments('chat-0'), [attachment]);
  });

  testWidgets(
    'a split draft survives switching and uses the configured send key',
    (tester) async {
      final backend = _AuditBackend(sendKeyMode: 'ctrl_enter');
      final controller = createHermeticController(backend: backend);
      try {
        await controller.initialize();
        await open(tester, controller, 'main');
        await openSplit(tester, controller, 'left');
        await mount(tester, controller);
        final editor = find.descendant(
          of: find.byType(SplitChatPane),
          matching: find.byType(EditableText),
        );
        await tester.enterText(editor, 'only in left');
        await openSplit(tester, controller, 'right');
        expect(tester.widget<EditableText>(editor).controller.text, isEmpty);
        controller.closeSplitConversation();
        await tester.pump();
        await openSplit(tester, controller, 'left');
        expect(
          tester.widget<EditableText>(editor).controller.text,
          'only in left',
        );
        await tester.enterText(editor, 'only in left');
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await pump(tester);
        expect(backend.sent, isEmpty);

        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await pump(tester);
        expect(backend.sent.single['cascadeId'], 'left');
        expect(backend.sent.single['items'], [
          {'text': 'only in left'},
        ]);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        controller.dispose();
      }
    },
  );

  testWidgets('a failed send preserves media alongside a newer draft', (
    tester,
  ) async {
    final backend = _AuditBackend();
    final controller = createHermeticController(backend: backend);
    try {
      await controller.initialize();
      await open(tester, controller, 'a');
      final failure = backend.hold('SendUserCascadeMessage', 'a');
      final sending = controller.sendMessage(
        'recover me',
        attachments: [attachment],
      );
      controller.setDraftText('a', 'new draft');
      await pump(tester);
      failure.finish(ok: false);
      await pump(tester);
      await sending;

      final failed = controller.queuedMessages.single;
      expect(failed.text, 'recover me');
      expect(failed.attachments, [attachment]);
      expect(failed.error, contains('test rejection'));
      expect(controller.getDraftText('a'), 'new draft');
      controller.retryQueuedMessage(failed);
      await pump(tester);
      expect(backend.sent.last['media'], [attachment.toMediaJson()]);
      expect(controller.getDraftText('a'), 'new draft');
      expect(controller.queuedMessages, isEmpty);
    } finally {
      controller.dispose();
    }
  });

  testWidgets('a known run stays with its chat when the split is reopened', (
    tester,
  ) async {
    final backend = _AuditBackend();
    final controller = createHermeticController(backend: backend);
    try {
      await controller.initialize();
      await open(tester, controller, 'a');
      backend.runUpdate('a', {'status': 'CASCADE_RUN_STATUS_RUNNING'});
      await pump(tester);
      await open(tester, controller, 'b');
      expect(controller.activeGenerating, isFalse);
      await openSplit(tester, controller, 'a');
      expect(controller.splitIsRunning, isTrue);
      await openSplit(tester, controller, 'b');
      expect(controller.splitIsRunning, isFalse);
      await open(tester, controller, 'a');
      expect(controller.activeGenerating, isTrue);
    } finally {
      controller.dispose();
    }
  });

  testWidgets(
    'a late split rejection stays retryable in its own conversation',
    (tester) async {
      final backend = _AuditBackend();
      final controller = createHermeticController(backend: backend);
      try {
        await controller.initialize();
        await openSplit(tester, controller, 'left');
        final failure = backend.hold('SendUserCascadeMessage', 'left');
        final sending = controller.sendSplitMessage('first question');
        await pump(tester);
        expect(controller.splitIsRunning, isTrue);

        await openSplit(tester, controller, 'right');
        expect(controller.splitIsRunning, isFalse);
        final second = controller.sendSplitMessage('second question');
        await pump(tester);
        await second;
        failure.finish(ok: false);
        await pump(tester);
        await sending;

        expect(controller.splitIsRunning, isTrue);
        expect(controller.splitSteps.last.text, 'second question');
        expect(controller.splitQueuedMessages, isEmpty);
        await openSplit(tester, controller, 'left');
        final failed = controller.splitQueuedMessages.single;
        expect(failed.text, 'first question');
        expect(failed.error, contains('test rejection'));
        expect(controller.splitSteps.map((step) => step.text), ['loaded']);
        controller.retryQueuedMessage(failed);
        await pump(tester);
        expect(backend.sent.last['cascadeId'], 'left');
        expect(backend.sent.last['items'], [
          {'text': 'first question'},
        ]);
        expect(controller.splitQueuedMessages, isEmpty);
      } finally {
        controller.dispose();
      }
    },
  );

  testWidgets(
    'an editor quote appears in the composer without moving its selection',
    (tester) async {
      final backend = _AuditBackend();
      final controller = createHermeticController(backend: backend);
      try {
        await controller.initialize();
        await open(tester, controller, 'a');
        await mount(tester, controller);
        final editor = find
            .descendant(
              of: find.byType(ChatPage),
              matching: find.byType(EditableText),
            )
            .last;
        await tester.enterText(editor, 'Explain this');
        final editing = tester.widget<EditableText>(editor).controller;
        editing.selection = const TextSelection(baseOffset: 0, extentOffset: 7);
        controller.appendToChatDraft('> selected source');
        await tester.pump();
        expect(editing.text, 'Explain this\n> selected source');
        expect(
          editing.selection,
          const TextSelection(baseOffset: 0, extentOffset: 7),
        );

        await tester.tap(find.byKey(const ValueKey('btn_send')));
        await pump(tester);
        expect(backend.sent.single['items'], [
          {'text': 'Explain this\n> selected source'},
        ]);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        controller.dispose();
      }
    },
  );

  testWidgets('a conversation search does not hide the next chat', (
    tester,
  ) async {
    final backend = _AuditBackend();
    final controller = createHermeticController(backend: backend);
    try {
      await controller.initialize();
      await open(tester, controller, 'a');
      await mount(tester, controller);
      final composer = find.widgetWithText(
        TextField,
        'Ask anything, @ to mention, / for actions',
      );
      await tester.tap(composer);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      final search = find.widgetWithText(TextField, 'Search in conversation…');
      await tester.enterText(search, 'only in a');
      await tester.pump();
      expect(find.text('loaded'), findsNothing);

      await open(tester, controller, 'b');
      expect(search, findsNothing);
      expect(find.text('loaded'), findsOneWidget);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      controller.dispose();
    }
  });

  testWidgets('deleting a split conversation clears its selection and draft', (
    tester,
  ) async {
    final backend = _AuditBackend();
    final controller = createHermeticController(backend: backend);
    try {
      await controller.initialize();
      await open(tester, controller, 'main');
      await openSplit(tester, controller, 'split');
      controller.setDraftText('split', 'unsent');
      final deleting = controller.deleteConversation('split');
      await pump(tester);
      await deleting;
      expect(controller.activeCascadeId, 'main');
      expect(controller.splitCascadeId, isNull);
      expect(controller.splitSteps, isEmpty);
      expect(controller.getDraftText('split'), isEmpty);
    } finally {
      controller.dispose();
    }
  });

  testWidgets('returning to a chat invalidates its first hydration request', (
    tester,
  ) async {
    final backend = _AuditBackend();
    final controller = createHermeticController(backend: backend);
    try {
      await controller.initialize();
      final snapshot = backend.hold('GetCascadeTrajectorySteps', 'a');
      final first = controller.selectConversation('a');
      await open(tester, controller, 'b');
      await open(tester, controller, 'a');
      snapshot.finish(
        data: {
          'steps': [response('stale'), response('stale tail')],
        },
      );
      await pump(tester);
      await first;
      expect(controller.activeSteps.map((step) => step.text), ['loaded']);
    } finally {
      controller.dispose();
    }
  });

  testWidgets(
    'returning to a chat after a queued turn hydrates dispatches the next queued message on idle',
    (tester) async {
      final backend = _AuditBackend();
      backend.stepsById['a'] = [userStep('initial'), response('loaded')];
      final controller = createHermeticController(backend: backend);
      try {
        await controller.initialize();
        await open(tester, controller, 'a');
        backend.runUpdate('a', {'status': 'CASCADE_RUN_STATUS_RUNNING'});
        await pump(tester);

        await controller.sendMessage('M1');
        await controller.sendMessage('M2');
        expect(backend.sent, isEmpty);
        expect(controller.queuedMessages.map((m) => m.text), ['M1', 'M2']);

        backend.runUpdate('a', {
          'mainTrajectoryUpdate': {'fullyIdle': true},
        });
        await pump(tester);
        expect(backend.sent, hasLength(1));
        expect(backend.sent.single['items'], [
          {'text': 'M1'},
        ]);
        expect(controller.queuedMessages.map((m) => m.text), ['M2']);

        await open(tester, controller, 'b');
        backend.stepsById['a'] = [
          userStep('initial'),
          response('loaded'),
          userStep('M1'),
          response('M1 reply'),
        ];
        await open(tester, controller, 'a');
        expect(
          controller.activeSteps.map((step) => step.text),
          ['initial', 'loaded', 'M1', 'M1 reply'],
        );
        expect(backend.sent, hasLength(1));

        backend.runUpdate('a', {
          'mainTrajectoryUpdate': {
            'fullyIdle': true,
            'stepsUpdate': {
              'indices': [2, 3],
              'steps': [userStep('M1'), response('M1 reply')],
            },
          },
        });
        await pump(tester);
        expect(backend.sent, hasLength(2));
        expect(backend.sent.last['items'], [
          {'text': 'M2'},
        ]);
        expect(controller.queuedMessages, isEmpty);
      } finally {
        controller.dispose();
      }
    },
  );

  testWidgets(
    'returning to a chat before a pending turn hydrates preserves queue ordering on stale idle',
    (tester) async {
      final backend = _AuditBackend();
      backend.stepsById['a'] = [userStep('same'), response('loaded')];
      final controller = createHermeticController(backend: backend);
      try {
        await controller.initialize();
        await open(tester, controller, 'a');
        backend.runUpdate('a', {'status': 'CASCADE_RUN_STATUS_RUNNING'});
        await pump(tester);

        await controller.sendMessage('same');
        await controller.sendMessage('M2');
        backend.runUpdate('a', {
          'mainTrajectoryUpdate': {'fullyIdle': true},
        });
        await pump(tester);
        expect(backend.sent, hasLength(1));

        await open(tester, controller, 'b');
        await open(tester, controller, 'a');
        backend.runUpdate('a', {
          'mainTrajectoryUpdate': {
            'fullyIdle': true,
            'stepsUpdate': {
              'indices': [0, 1],
              'steps': [userStep('same'), response('loaded')],
            },
          },
        });
        await pump(tester);
        expect(backend.sent, hasLength(1));
        expect(controller.queuedMessages.map((m) => m.text), ['M2']);

        backend.runUpdate('a', {
          'mainTrajectoryUpdate': {
            'fullyIdle': true,
            'stepsUpdate': {
              'indices': [2, 3],
              'steps': [userStep('same'), response('M1 reply')],
            },
          },
        });
        await pump(tester);
        expect(backend.sent, hasLength(2));
        expect(backend.sent.last['items'], [
          {'text': 'M2'},
        ]);
        expect(controller.queuedMessages, isEmpty);
      } finally {
        controller.dispose();
      }
    },
  );

  testWidgets(
    'a pending turn observed during delayed hydration dispatches the next queued message',
    (tester) async {
      final backend = _AuditBackend();
      final controller = createHermeticController(backend: backend);
      try {
        await controller.initialize();
        await open(tester, controller, 'a');
        backend.runUpdate('a', {'status': 'CASCADE_RUN_STATUS_RUNNING'});
        await pump(tester);

        await controller.sendMessage('M1');
        await controller.sendMessage('M2');
        backend.runUpdate('a', {
          'mainTrajectoryUpdate': {'fullyIdle': true},
        });
        await pump(tester);
        expect(backend.sent, hasLength(1));

        await open(tester, controller, 'b');
        final snapshot = backend.hold('GetCascadeTrajectorySteps', 'a');
        final returning = controller.selectConversation('a');
        await pump(tester);
        backend.runUpdate('a', {
          'mainTrajectoryUpdate': {'fullyIdle': true},
        });
        await pump(tester);
        expect(backend.sent, hasLength(1));

        snapshot.finish(
          data: {
            'steps': [response('loaded'), userStep('M1'), response('M1 reply')],
          },
        );
        await pump(tester);
        await returning;
        expect(backend.sent, hasLength(2));
        expect(backend.sent.last['items'], [
          {'text': 'M2'},
        ]);
        expect(controller.queuedMessages, isEmpty);
      } finally {
        controller.dispose();
      }
    },
  );

  testWidgets(
    'a stream reconnect sync hydrating a pending turn does not stall the next queued message',
    (tester) async {
      final backend = _AuditBackend();
      final controller = createHermeticController(backend: backend);
      try {
        await controller.initialize();
        await open(tester, controller, 'a');
        backend.runUpdate('a', {'status': 'CASCADE_RUN_STATUS_RUNNING'});
        await pump(tester);

        await controller.sendMessage('M1');
        await controller.sendMessage('M2');
        backend.runUpdate('a', {
          'mainTrajectoryUpdate': {'fullyIdle': true},
        });
        await pump(tester);
        expect(backend.sent, hasLength(1));

        backend.stepsById['a'] = [response('loaded'), userStep('M1')];
        backend.closeStream('agent_state');
        await pump(tester, rounds: 8);
        expect(controller.activeSteps.map((s) => s.text), ['loaded', 'M1']);
        expect(backend.sent, hasLength(1));

        backend.runUpdate('a', {
          'mainTrajectoryUpdate': {
            'fullyIdle': true,
            'stepsUpdate': {
              'indices': [1, 2],
              'steps': [userStep('M1'), response('M1 reply')],
            },
          },
        });
        await pump(tester);
        expect(backend.sent, hasLength(2));
        expect(backend.sent.last['items'], [
          {'text': 'M2'},
        ]);
        expect(controller.queuedMessages, isEmpty);
      } finally {
        controller.dispose();
      }
    },
  );

  testWidgets(
    'coalesced summary idle after refreshConversations dispatches the next queued message',
    (tester) async {
      final backend = _AuditBackend();
      backend.trajectorySummaries['a'] = {
        'stepCount': 1,
        'status': 'CASCADE_RUN_STATUS_RUNNING',
        'notFullyIdle': true,
      };
      final controller = createHermeticController(backend: backend);
      try {
        await controller.initialize();
        final initialRefresh = controller.refreshConversations();
        await pump(tester);
        await initialRefresh;
        // Let the 3s cold-start follow-up refresh finish before testing queue transitions.
        await tester.pump(const Duration(seconds: 3));
        await pump(tester);

        await open(tester, controller, 'a');
        await controller.sendMessage('M1');
        await controller.sendMessage('M2');

        backend.trajectorySummaries['a'] = {
          'stepCount': 3,
          'status': 'CASCADE_RUN_STATUS_IDLE',
          'notFullyIdle': false,
        };
        backend.runUpdate('a', {
          'mainTrajectoryUpdate': {'fullyIdle': true},
        });
        await pump(tester);
        expect(backend.sent, hasLength(1));

        await open(tester, controller, 'b');
        expect(backend.sent, hasLength(1));

        backend.summaryUpdate('a', {
          'stepCount': 3,
          'status': 'CASCADE_RUN_STATUS_IDLE',
          'notFullyIdle': false,
        });
        await pump(tester);
        expect(backend.sent, hasLength(2));
        expect(backend.sent.last['cascadeId'], 'a');
        expect(backend.sent.last['items'], [
          {'text': 'M2'},
        ]);
        await open(tester, controller, 'a');
        expect(controller.queuedMessages, isEmpty);
      } finally {
        controller.dispose();
      }
    },
  );

  testWidgets(
    'SendUserCascadeMessage confirmation carrying the turn unblocks the next queued message on idle',
    (tester) async {
      final backend = _AuditBackend();
      final controller = createHermeticController(backend: backend);
      try {
        await controller.initialize();
        await open(tester, controller, 'a');
        backend.runUpdate('a', {'status': 'CASCADE_RUN_STATUS_RUNNING'});
        await pump(tester);

        await controller.sendMessage('M1');
        await controller.sendMessage('M2');
        final sendHold = backend.hold('SendUserCascadeMessage', 'a');
        backend.runUpdate('a', {
          'mainTrajectoryUpdate': {'fullyIdle': true},
        });
        await pump(tester);
        expect(backend.sent, hasLength(1));

        sendHold.finish(
          data: {
            'steps': [response('loaded'), userStep('M1'), response('M1 reply')],
          },
        );
        await pump(tester);
        backend.runUpdate('a', {
          'mainTrajectoryUpdate': {'fullyIdle': true},
        });
        await pump(tester);
        expect(backend.sent, hasLength(2));
        expect(backend.sent.last['items'], [
          {'text': 'M2'},
        ]);
        expect(controller.queuedMessages, isEmpty);
      } finally {
        controller.dispose();
      }
    },
  );

  testWidgets(
    'sendSplitMessage queues behind active queued messages and uses active planner/permission config',
    (tester) async {
      final backend = _AuditBackend();
      final controller = createHermeticController(backend: backend);
      try {
        await controller.initialize();
        await open(tester, controller, 'a');
        await openSplit(tester, controller, 'a');
        controller.setPlannerMode('fast');
        final settingPreset = controller.setPermissionPreset(
          'AGENT_PERMISSION_PRESET_REVIEW',
        );
        await pump(tester);
        await settingPreset;
        backend.runUpdate('a', {'status': 'CASCADE_RUN_STATUS_RUNNING'});
        await pump(tester);

        await controller.sendMessage('M1');
        await controller.sendMessage('M2');
        await controller.sendSplitMessage('M3');
        expect(backend.sent, isEmpty);
        expect(controller.queuedMessages.map((m) => m.text), ['M1', 'M2', 'M3']);
        expect(
          controller.splitQueuedMessages.map((m) => m.text),
          ['M1', 'M2', 'M3'],
        );

        backend.runUpdate('a', {
          'mainTrajectoryUpdate': {'fullyIdle': true},
        });
        await pump(tester);
        expect(
          backend.sent.map((b) => ((b['items'] as List).single as Map)['text']),
          ['M1'],
        );

        backend.runUpdate('a', {
          'mainTrajectoryUpdate': {
            'fullyIdle': true,
            'stepsUpdate': {
              'indices': [1],
              'steps': [userStep('M1')],
            },
          },
        });
        await pump(tester);
        expect(
          backend.sent.map((b) => ((b['items'] as List).single as Map)['text']),
          ['M1', 'M2'],
        );

        backend.runUpdate('a', {
          'mainTrajectoryUpdate': {
            'fullyIdle': true,
            'stepsUpdate': {
              'indices': [2],
              'steps': [userStep('M2')],
            },
          },
        });
        await pump(tester);
        expect(
          backend.sent.map((b) => ((b['items'] as List).single as Map)['text']),
          ['M1', 'M2', 'M3'],
        );
        expect(controller.queuedMessages, isEmpty);
        expect(controller.splitQueuedMessages, isEmpty);

        final m3Cascade =
            backend.sent.last['cascadeConfig'] as Map<String, dynamic>;
        final m3Planner =
            m3Cascade['plannerConfig'] as Map<String, dynamic>;
        expect(m3Planner.containsKey('conversational'), isFalse);
        expect(m3Cascade['conversationHistoryConfig'], isEmpty);
        expect(backend.sent.last['customAgentSpec'], {
          'builtinAgent': {
            'defaultAgent': {
              'isGoogle': false,
              'isInteractive': true,
              'surface': 'AGENT_SURFACE_HUB',
            },
          },
        });
        expect(
          ((m3Planner['toolConfig'] as Map<String, dynamic>)['permissionConfig']
              as Map<String, dynamic>)['effectivePermissionPreset'],
          'AGENT_PERMISSION_PRESET_REVIEW',
        );
      } finally {
        controller.dispose();
      }
    },
  );

  testWidgets(
    'revertToStep refreshes splitSteps when split view shows the same conversation',
    (tester) async {
      final backend = _AuditBackend();
      backend.stepsById['a'] = [
        userStep('u0'),
        response('r0'),
        userStep('u1'),
        response('r1'),
      ];
      final controller = createHermeticController(backend: backend);
      try {
        await controller.initialize();
        await open(tester, controller, 'a');
        await openSplit(tester, controller, 'a');
        expect(
          controller.activeSteps.map((s) => s.text),
          ['u0', 'r0', 'u1', 'r1'],
        );
        expect(
          controller.splitSteps.map((s) => s.text),
          ['u0', 'r0', 'u1', 'r1'],
        );

        backend.stepsById['a'] = [userStep('u0'), response('r0')];
        final reverting = controller.revertToStep(1);
        await pump(tester);
        expect(await reverting, isTrue);
        expect(controller.activeSteps.map((s) => s.text), ['u0', 'r0']);
        expect(controller.splitSteps.map((s) => s.text), ['u0', 'r0']);
      } finally {
        controller.dispose();
      }
    },
  );

  testWidgets(
    'SplitChatPane._send isolates and clears only the split draft when sharing the active conversation',
    (tester) async {
      final backend = _AuditBackend();
      final controller = createHermeticController(backend: backend);
      try {
        await controller.initialize();
        await open(tester, controller, 'a');
        await openSplit(tester, controller, 'a');
        controller.setDraftText('a', 'primary draft');
        controller.setDraftAttachments('a', [attachment]);
        await mount(tester, controller);

        final primaryEditor = find
            .descendant(
              of: find.byType(ChatPage),
              matching: find.byType(EditableText),
            )
            .last;
        final splitEditor = find.descendant(
          of: find.byType(SplitChatPane),
          matching: find.byType(EditableText),
        );
        expect(
          tester.widget<EditableText>(primaryEditor).controller.text,
          'primary draft',
        );
        expect(tester.widget<EditableText>(splitEditor).controller.text, isEmpty);

        await tester.enterText(splitEditor, 'split message');
        await tester.pump();
        expect(
          tester.widget<EditableText>(primaryEditor).controller.text,
          'primary draft',
        );
        expect(controller.getDraftText('a'), 'primary draft');
        expect(controller.getDraftAttachments('a'), [attachment]);

        await tester.tap(
          find.descendant(
            of: find.byType(SplitChatPane),
            matching: find.byIcon(Symbols.arrow_forward_rounded),
          ),
        );
        await pump(tester);

        expect(backend.sent, hasLength(1));
        expect(backend.sent.single['cascadeId'], 'a');
        expect(backend.sent.single['items'], [
          {'text': 'split message'},
        ]);
        expect(backend.sent.single['media'], isNull);
        expect(tester.widget<EditableText>(splitEditor).controller.text, isEmpty);
        expect(controller.getDraftText('a', split: true), isEmpty);
        expect(
          tester.widget<EditableText>(primaryEditor).controller.text,
          'primary draft',
        );
        expect(controller.getDraftText('a'), 'primary draft');
        expect(controller.getDraftAttachments('a'), [attachment]);

        backend.runUpdate('a', {
          'mainTrajectoryUpdate': {
            'fullyIdle': true,
            'stepsUpdate': {
              'indices': [1, 2],
              'steps': [userStep('split message'), response('split reply')],
            },
          },
        });
        await pump(tester);

        await tester.tap(find.byKey(const ValueKey('btn_send')));
        await pump(tester);
        expect(backend.sent, hasLength(2));
        expect(backend.sent.last['items'], [
          {'text': 'primary draft'},
        ]);
        expect(backend.sent.last['media'], [attachment.toMediaJson()]);
        expect(controller.getDraftText('a'), isEmpty);
        expect(controller.getDraftAttachments('a'), isEmpty);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        controller.dispose();
      }
    },
  );

  testWidgets(
    'dismissQueuedMessage does not remove a queued message while it is being edited',
    (tester) async {
      final backend = _AuditBackend();
      final controller = createHermeticController(backend: backend);
      try {
        await controller.initialize();
        await open(tester, controller, 'a');
        await openSplit(tester, controller, 'a');
        backend.runUpdate('a', {'status': 'CASCADE_RUN_STATUS_RUNNING'});
        await pump(tester);

        await controller.sendMessage('draft 1');
        await controller.sendMessage('draft 2');
        final first = controller.queuedMessages.first;
        expect(controller.beginQueuedMessageEdit(first), isTrue);
        expect(first.editing, isTrue);

        controller.dismissQueuedMessage(first);
        expect(controller.queuedMessages, hasLength(2));

        controller.finishQueuedMessageEdit(first, 'edited 1');
        expect(first.editing, isFalse);
        expect(first.text, 'edited 1');

        backend.runUpdate('a', {
          'mainTrajectoryUpdate': {'fullyIdle': true},
        });
        await pump(tester);
        expect(backend.sent.single['items'], [
          {'text': 'edited 1'},
        ]);
      } finally {
        controller.dispose();
      }
    },
  );
}

Future<void> mount(WidgetTester tester, AgyController controller) async {
  tester.view.physicalSize = const Size(1280, 900);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
  await tester.pumpWidget(AgyClientApp(controller: controller));
  await tester.pump(const Duration(milliseconds: 350));
}

Future<void> pump(WidgetTester tester, {int rounds = 4}) async {
  for (var i = 0; i < rounds; i++) {
    await tester.pump(const Duration(milliseconds: 250));
  }
}

Future<void> open(
  WidgetTester tester,
  AgyController controller,
  String id,
) async {
  final opening = controller.selectConversation(id);
  await pump(tester);
  await opening;
}

Future<void> openSplit(
  WidgetTester tester,
  AgyController controller,
  String id,
) async {
  final opening = controller.openSplitConversation(id);
  await pump(tester);
  await opening;
}

class _SelectingController extends HermeticTestController {
  _SelectingController(FakeNativeBackend backend) : super(backend: backend);

  String selected = 'a';

  @override
  String get activeCascadeId => selected;
}

class _AttachmentController extends HermeticTestController {
  _AttachmentController(FakeNativeBackend backend) : super(backend: backend);

  Completer<void>? added;

  @override
  void setDraftAttachments(
    String? cascadeId,
    List<PendingAttachment> items, {
    bool split = false,
  }) {
    super.setDraftAttachments(cascadeId, items, split: split);
    if (items.isNotEmpty && added?.isCompleted == false) added!.complete();
  }
}

final class _PickedFile extends PlatformFile {
  _PickedFile(this.uri);

  @override
  final Uri uri;

  @override
  String get name => 'only-in-a.txt';

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _DelayedPicker extends FilePickerPlatform {
  final started = Completer<void>();
  final result = Completer<List<PlatformFile>>.sync();

  @override
  Future<List<PlatformFile>> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    AndroidOptions androidOptions = const AndroidOptions(),
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) {
    started.complete();
    return result.future;
  }
}

class _Held {
  _Held(this.events);
  final List<CoreEvent> events;
  String? requestId;

  void finish({Map<String, dynamic> data = const {}, bool ok = true}) {
    events.add(
      CoreEvent(
        type: 'rpcResult',
        raw: {
          'requestId': requestId!,
          'ok': ok,
          'data': data,
          if (!ok) 'error': 'test rejection',
        },
      ),
    );
  }
}

class _AuditBackend extends FakeNativeBackend {
  _AuditBackend({String sendKeyMode = 'enter'})
    : super(
        nativeLoaded: false,
        serverState: 'running',
        initialSettings: ClientSettings(
          autoStartServer: false,
          sendKeyMode: sendKeyMode,
        ),
      );

  final List<CoreEvent> _events = [];
  final List<Map<String, dynamic>> sent = [];
  final Map<({String method, String? id}), _Held> _held = {};
  final Map<String, List<Map<String, dynamic>>> stepsById = {};
  final Map<String, Map<String, dynamic>> trajectorySummaries = {};

  _Held hold(String method, [String? id]) {
    final h = _Held(_events);
    _held[(method: method, id: id)] = h;
    return h;
  }

  void runUpdate(String id, Map<String, dynamic> update) {
    _events.add(
      CoreEvent(
        type: 'streamMessage',
        raw: {
          'streamId': 'agent_state',
          'payload': {
            'update': {'conversationId': id, ...update},
          },
        },
      ),
    );
  }

  void summaryUpdate(String id, Map<String, dynamic> update) {
    _events.add(
      CoreEvent(
        type: 'streamMessage',
        raw: {
          'streamId': 'summaries_local',
          'payload': {
            'updates': {id: update},
          },
        },
      ),
    );
  }

  void closeStream(String streamId) {
    _events.add(
      CoreEvent(
        type: 'streamClosed',
        raw: {'streamId': streamId, 'error': 'EOF'},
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
    if (method == 'SendUserCascadeMessage') sent.add(body);
    final held = _held.remove((
      method: method,
      id: body['cascadeId'] as String?,
    ));
    if (held != null) {
      held.requestId = requestId;
      return;
    }
    _events.add(
      CoreEvent(
        type: 'rpcResult',
        raw: {
          'requestId': requestId,
          'ok': true,
          'data': switch (method) {
            'StartCascade' => <String, dynamic>{'cascadeId': 'side'},
            'GetCascadeTrajectorySteps' => <String, dynamic>{
              'steps': stepsById[body['cascadeId']] ?? [response('loaded')],
            },
            'GetAllCascadeTrajectories' => trajectorySummaries.isEmpty
                ? <String, dynamic>{}
                : <String, dynamic>{
                    'trajectorySummaries': <String, dynamic>{
                      for (final entry in trajectorySummaries.entries)
                        entry.key: Map<String, dynamic>.of(entry.value),
                    },
                  },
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
