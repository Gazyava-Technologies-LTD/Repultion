import 'dart:async';
import 'dart:io';

import 'package:agy_client/core/agy_controller.dart';
import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/core/updates/backend.dart';
import 'package:agy_client/ui/pages/chat/message_actions.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _ChatLowBackend extends FakeNativeBackend {
  _ChatLowBackend({ClientSettings? initialSettings})
    : super(
        nativeLoaded: false,
        serverState: 'running',
        supportsEventWakeup: true,
        initialSettings:
            initialSettings ?? const ClientSettings(autoStartServer: false),
      );

  final List<(String level, String tag, String message)> diagLogs = [];

  @override
  void logDiag(String level, String tag, String message) {
    diagLogs.add((level, tag, message));
  }

  void emitAgentState(
    String cascadeId,
    Map<String, dynamic> step, {
    required int stepIndex,
  }) {
    enqueueEvent(
      CoreEvent(
        type: 'streamMessage',
        raw: {
          'streamId': 'agent_state',
          'payload': {
            'update': {
              'conversationId': cascadeId,
              'mainTrajectoryUpdate': {
                'stepsUpdate': {
                  'indices': [stepIndex],
                  'steps': [step],
                },
              },
            },
          },
        },
      ),
    );
  }
}

class _ChatLowController extends AgyController {
  _ChatLowController({
    required _ChatLowBackend backend,
    Map<String, Future<Map<String, dynamic>> Function(Map<String, dynamic>)>?
    handlers,
  }) : this._(
         _createTempDir(),
         backend: backend,
         handlers: handlers,
       );

  _ChatLowController._(
    this._tempDir, {
    required _ChatLowBackend backend,
    Map<String, Future<Map<String, dynamic>> Function(Map<String, dynamic>)>?
    handlers,
  }) : _handlers = handlers ?? {},
       super(
         backend: backend,
         watchSettings: false,
         readAlphaGateState: () async => backend.getAlphaGateState(),
         readLocalBackends: (active, discovered, root) async =>
             readLocalBackendFiles(active, discovered, root),
         geminiConfigFile: p.join(_tempDir.path, 'gemini.json'),
         managedBackendsDir: p.join(_tempDir.path, 'backends'),
       );

  final Directory _tempDir;
  final Map<
    String,
    Future<Map<String, dynamic>> Function(Map<String, dynamic>)
  >
  _handlers;
  final List<(String method, Map<String, dynamic> body)> calls = [];

  static Directory _createTempDir() {
    final directory = Directory.systemTemp.createTempSync('agy-chat-low-');
    addTearDown(() => directory.deleteSync(recursive: true));
    return directory;
  }

  List<Map<String, dynamic>> get sentMessages => [
    for (final call in calls)
      if (call.$1 == 'SendUserCascadeMessage') call.$2,
  ];

  int get revertCount =>
      calls.where((call) => call.$1 == 'RevertToCascadeStep').length;

  int get lastWaitingStepIndex => conversationState.lastWaitingStepIndex;

  Future<void> sendSplitRaw(String cascadeId, String text) =>
      messageQueue.sendSplitMessageForId(cascadeId, text, null);

  @override
  Map<String, String> get gitEnvironment => hermeticGitEnvironment;

  @override
  Future<void> refreshWslDistros() async {}

  @override
  Future<void> initialize({String? dataDir}) =>
      super.initialize(dataDir: dataDir ?? _tempDir.path);

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    calls.add((method, Map<String, dynamic>.from(body)));
    final handler = _handlers[method];
    if (handler != null) return handler(body);
    return const {};
  }
}

Future<void> _waitUntil(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 10),
  String reason = 'Condition was not met in time',
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail(reason);
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Map<String, dynamic> _cmdStep({
  required String status,
  Map<String, dynamic>? requestedInteraction,
  String stdout = '',
}) => {
  'type': 'CORTEX_STEP_TYPE_RUN_COMMAND',
  'status': status,
  'runCommand': {
    'commandLine': 'echo hi',
    if (stdout.isNotEmpty) 'stdout': stdout,
  },
  'requestedInteraction': ?requestedInteraction,
};

const _reqA = {
  'runCommand': {'proposedCommandLine': 'echo hi'},
};

const _reqB = {
  'runCommand': {'proposedCommandLine': 'echo next'},
};

Map<String, dynamic> _userStepWithMedia(
  String text,
  List<Map<String, dynamic>> media,
) => {
  'type': 'CORTEX_STEP_TYPE_USER_INPUT',
  'status': 'CORTEX_STEP_STATUS_DONE',
  'userInput': {
    'items': [
      if (text.isNotEmpty) {'text': text},
    ],
    if (media.isNotEmpty) 'media': media,
  },
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('CH-11', () {
    test(
      'opening a waiting conversation does not play the confirmation alert',
      () async {
        final playedSounds = <Object?>[];
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(SystemChannels.platform, (
          call,
        ) async {
          if (call.method == 'SystemSound.play') {
            playedSounds.add(call.arguments);
          }
          return null;
        });
        addTearDown(
          () =>
              messenger.setMockMethodCallHandler(SystemChannels.platform, null),
        );

        final heldHistory = Completer<Map<String, dynamic>>();
        final historyRequested = Completer<void>();
        final backend = _ChatLowBackend(
          initialSettings: const ClientSettings(
            autoStartServer: false,
            notifyPermissionPrompt: true,
            notifySound: true,
          ),
        );
        final ctrl = _ChatLowController(
          backend: backend,
          handlers: {
            'GetCascadeTrajectorySteps': (body) async {
              final id = body['cascadeId'];
              if (id == 'conv-held') {
                if (!historyRequested.isCompleted) historyRequested.complete();
                return heldHistory.future;
              }
              return {
                'steps': [
                  _cmdStep(status: 'CORTEX_STEP_STATUS_DONE'),
                  _cmdStep(status: 'CORTEX_STEP_STATUS_DONE'),
                  _cmdStep(status: 'CORTEX_STEP_STATUS_DONE'),
                  _cmdStep(
                    status: 'CORTEX_STEP_STATUS_WAITING',
                    requestedInteraction: _reqA,
                  ),
                ],
              };
            },
          },
        );
        addTearDown(ctrl.dispose);
        await ctrl.initialize();

        // 1. Opening a conversation with an already-waiting step must not alert.
        await ctrl.selectConversation('conv-wait');
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(playedSounds, isEmpty);
        expect(ctrl.inAppNotice, isNull);
        expect(ctrl.lastWaitingStepIndex, 3);

        // Echoing the already-waiting step with updated output must not alert.
        backend.emitAgentState(
          'conv-wait',
          _cmdStep(
            status: 'CORTEX_STEP_STATUS_WAITING',
            requestedInteraction: _reqA,
            stdout: 'echoed',
          ),
          stepIndex: 3,
        );
        await _waitUntil(
          () => ctrl.activeSteps.any((s) => s.index == 3 && s.codeOrOutput == 'echoed'),
          reason: 'Echo update for step 3 did not arrive',
        );
        expect(playedSounds, isEmpty);
        expect(ctrl.inAppNotice, isNull);

        // A step transitioning into waiting during live observation must alert.
        backend.emitAgentState(
          'conv-wait',
          _cmdStep(
            status: 'CORTEX_STEP_STATUS_WAITING',
            requestedInteraction: _reqB,
          ),
          stepIndex: 4,
        );
        await _waitUntil(
          () => ctrl.activeSteps.any((s) => s.index == 4 && s.waitingForInteraction),
          reason: 'Step 4 waiting update did not arrive',
        );
        expect(playedSounds, hasLength(1));
        expect(ctrl.inAppNotice, 'Agent is waiting for your confirmation');
        expect(ctrl.lastWaitingStepIndex, 4);

        // 2. Waiting steps streamed while loadingConversation is true must not alert.
        playedSounds.clear();
        ctrl.clearInAppNotice();
        final selectHeld = ctrl.selectConversation('conv-held');
        await historyRequested.future;
        expect(ctrl.loadingConversation, isTrue);

        backend.emitAgentState(
          'conv-held',
          _cmdStep(
            status: 'CORTEX_STEP_STATUS_WAITING',
            requestedInteraction: _reqA,
          ),
          stepIndex: 1,
        );
        await _waitUntil(
          () => ctrl.activeSteps.any((s) => s.index == 1 && s.waitingForInteraction),
          reason: 'Streamed step 1 during load did not arrive',
        );

        backend.emitAgentState(
          'conv-held',
          _cmdStep(
            status: 'CORTEX_STEP_STATUS_WAITING',
            requestedInteraction: _reqB,
          ),
          stepIndex: 2,
        );
        await _waitUntil(
          () => ctrl.activeSteps.any((s) => s.index == 2 && s.waitingForInteraction),
          reason: 'Streamed step 2 during load did not arrive',
        );

        heldHistory.complete({
          'steps': [
            _cmdStep(status: 'CORTEX_STEP_STATUS_DONE'),
            _cmdStep(
              status: 'CORTEX_STEP_STATUS_WAITING',
              requestedInteraction: _reqA,
            ),
          ],
        });
        await selectHeld;
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(ctrl.loadingConversation, isFalse);
        expect(playedSounds, isEmpty);
        expect(ctrl.inAppNotice, isNull);
        expect(ctrl.lastWaitingStepIndex, 2);
      },
    );
  });

  group('CH-15', () {
    test('timed out send with server-side media can be retried', () async {
      var failSend = true;
      var history = <Map<String, dynamic>>[];
      final backend = _ChatLowBackend();
      final ctrl = _ChatLowController(
        backend: backend,
        handlers: {
          'GetCascadeTrajectorySteps': (_) async => {
            'status': 'CASCADE_RUN_STATUS_IDLE',
            'steps': history,
          },
          'SendUserCascadeMessage': (_) async {
            if (failSend) {
              throw TimeoutException('Send timed out');
            }
            return const {};
          },
        },
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      await ctrl.selectConversation('conv-media');

      // Parse server-side media (uri only, no inlineData).
      final parsedStep = ChatStep.fromJson(
        0,
        _userStepWithMedia('original', [
          {
            'mimeType': 'image/png',
            'uri': 'file:///server/media/1.png',
            'description': 'shot.png',
          },
        ]),
      );
      final serverMedia = parsedStep.mediaBase64.single;

      // History contains a different server-side uri -> must NOT block retry.
      history = [
        _userStepWithMedia('retry uri', [
          {
            'mimeType': 'image/png',
            'uri': 'file:///server/media/other.png',
            'description': 'other.png',
          },
        ]),
      ];
      await ctrl.sendMessage('retry uri', attachments: [serverMedia]);
      expect(ctrl.sentMessages, hasLength(1));
      final firstMedia = (ctrl.sentMessages.single['media'] as List).single as Map;
      expect(firstMedia['uri'], 'file:///server/media/1.png');
      expect(firstMedia.containsKey('inlineData'), isFalse);

      final queued = ctrl.queuedMessages.single;
      expect(queued.error, contains('timed out'));

      failSend = false;
      ctrl.retryQueuedMessage(queued);
      await _waitUntil(
        () => ctrl.queuedMessages.isEmpty,
        reason: 'Timed-out server-side media send could not be retried',
      );
      expect(ctrl.sentMessages, hasLength(2));

      // Sending on a clean conversation with matching server-side uri in history reconciles without re-sending.
      history = const [];
      await ctrl.selectConversation('conv-media-landed');
      failSend = true;
      history = [
        _userStepWithMedia('landed uri', [
          {
            'mimeType': 'image/png',
            'uri': 'file:///server/media/1.png',
            'description': 'shot.png',
          },
        ]),
      ];
      await ctrl.sendMessage('landed uri', attachments: [serverMedia]);
      expect(ctrl.queuedMessages, isEmpty);
      expect(ctrl.sentMessages, hasLength(3));

      // Scenario B (inlineData -> uri-only): must stay ambiguous without sending a duplicate.
      history = const [];
      await ctrl.selectConversation('conv-media-inline');
      const inlineAtt = PendingAttachment(
        name: 'shot.png',
        mimeType: 'image/png',
        base64Data: 'AQID',
      );
      history = [
        _userStepWithMedia('inline timeout', [
          {
            'mimeType': 'image/png',
            'uri': 'file:///server/media/2.png',
            'description': 'shot.png',
          },
        ]),
      ];
      failSend = true;
      await ctrl.sendMessage('inline timeout', attachments: [inlineAtt]);
      expect(ctrl.sentMessages, hasLength(4));
      final inlineQueued = ctrl.queuedMessages.single;
      expect(inlineQueued.error, contains('timed out'));

      failSend = false;
      ctrl.retryQueuedMessage(inlineQueued);
      await _waitUntil(
        () =>
            inlineQueued.error != null &&
            inlineQueued.error!.contains('Could not confirm'),
        reason:
            'Cross-representation inlineData vs uri-only step must stay ambiguous',
      );
      expect(ctrl.queuedMessages, hasLength(1));
      expect(ctrl.sentMessages, hasLength(4));

      // Resending the same payload still reconciles against the unconfirmed turn (no duplicate).
      await ctrl.sendMessage('inline timeout', attachments: [inlineAtt]);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(ctrl.queuedMessages, hasLength(1));
      expect(ctrl.sentMessages, hasLength(4));
      ctrl.dismissQueuedMessage(inlineQueued);
      expect(ctrl.queuedMessages, isEmpty);

      // Reverse Scenario B (uri-only -> inlineData-only): also ambiguous, no silent duplicate.
      history = const [];
      await ctrl.selectConversation('conv-media-uri-vs-inline');
      history = [
        _userStepWithMedia('uri timeout', [
          {
            'mimeType': 'image/png',
            'inlineData': 'AQID',
            'description': 'shot.png',
          },
        ]),
      ];
      failSend = true;
      await ctrl.sendMessage('uri timeout', attachments: [serverMedia]);
      expect(ctrl.sentMessages, hasLength(5));
      final reverseQueued = ctrl.queuedMessages.single;
      failSend = false;
      ctrl.retryQueuedMessage(reverseQueued);
      await _waitUntil(
        () =>
            reverseQueued.error != null &&
            reverseQueued.error!.contains('Could not confirm'),
        reason:
            'Cross-representation uri-only vs inlineData step must stay ambiguous',
      );
      expect(ctrl.queuedMessages, hasLength(1));
      expect(ctrl.sentMessages, hasLength(5));
    });
  });

  group('CH-21', () {
    test('edit and resend never sends empty inlineData', () async {
      // Remote-host file URI where fileUriToPath returns empty string must retain uri.
      final remoteParsed = ChatStep.fromJson(
        0,
        _userStepWithMedia('remote', [
          {
            'mimeType': 'image/png',
            'uri': 'file://remote-host/share/img.png',
            'description': 'img.png',
          },
        ]),
      ).mediaBase64.single;
      final remoteJson = remoteParsed.toMediaJson();
      expect(remoteJson.containsKey('inlineData'), isFalse);
      expect(remoteJson['uri'], 'file://remote-host/share/img.png');

      // Local filePath with empty base64Data serializes as uri without inlineData.
      const pathOnly = PendingAttachment(
        name: 'local.png',
        mimeType: 'image/png',
        base64Data: '',
        filePath: '/tmp/local.png',
      );
      final pathOnlyJson = pathOnly.toMediaJson();
      expect(pathOnlyJson.containsKey('inlineData'), isFalse);
      expect(pathOnlyJson['uri'], 'file:///tmp/local.png');

      // Completely empty and whitespace-only attachments never serialize inlineData.
      const broken = PendingAttachment(
        name: 'broken.png',
        mimeType: 'image/png',
        base64Data: '',
      );
      const whitespaceOnly = PendingAttachment(
        name: 'ws.png',
        mimeType: 'image/png',
        base64Data: '   \n\t ',
      );
      expect(broken.hasSendableMedia, isFalse);
      expect(broken.toMediaJson().containsKey('inlineData'), isFalse);
      expect(whitespaceOnly.hasSendableMedia, isFalse);
      expect(whitespaceOnly.toMediaJson().containsKey('inlineData'), isFalse);

      // parseMedia ignores whitespace-only inlineData when uri is empty.
      final wsStep = ChatStep.fromJson(
        0,
        _userStepWithMedia('ws', [
          {'mimeType': 'image/png', 'inlineData': '   '},
        ]),
      );
      expect(wsStep.mediaBase64, isEmpty);

      final backend = _ChatLowBackend();
      final ctrl = _ChatLowController(
        backend: backend,
        handlers: {
          'GetCascadeTrajectorySteps': (_) async => const {
            'status': 'CASCADE_RUN_STATUS_IDLE',
            'steps': [],
          },
        },
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      await ctrl.selectConversation('conv-edit');

      // 1. Editing with uri-only attachment sends uri and no inlineData.
      final okUri = await ctrl.editAndResendMessage(
        cascadeId: 'conv-edit',
        stepIndex: 0,
        text: 'edited with uri',
        attachments: [remoteParsed],
      );
      expect(okUri, isTrue);
      expect(ctrl.sentMessages, hasLength(1));
      final uriMedia = (ctrl.sentMessages.last['media'] as List).single as Map;
      expect(uriMedia['uri'], 'file://remote-host/share/img.png');
      expect(uriMedia.containsKey('inlineData'), isFalse);

      // 2. Editing with broken attachment + text drops attachment with warning and omits media.
      await ctrl.selectConversation('conv-edit-drop');
      final okDrop = await ctrl.editAndResendMessage(
        cascadeId: 'conv-edit-drop',
        stepIndex: 0,
        text: 'edited without broken',
        attachments: [broken, whitespaceOnly],
      );
      expect(okDrop, isTrue);
      expect(ctrl.sentMessages, hasLength(2));
      expect(ctrl.sentMessages.last['items'], [
        {'text': 'edited without broken'},
      ]);
      expect(ctrl.sentMessages.last.containsKey('media'), isFalse);
      expect(
        backend.diagLogs.any((w) => w.$1 == 'WARN' && w.$2 == 'EDIT_RESEND'),
        isTrue,
      );

      // 3. Editing with only broken attachment and empty text aborts without reverting or sending.
      final revertsBefore = ctrl.revertCount;
      final sendsBefore = ctrl.sentMessages.length;
      final okEmpty = await ctrl.editAndResendMessage(
        cascadeId: 'conv-edit-drop',
        stepIndex: 0,
        text: '   ',
        attachments: [broken],
      );
      expect(okEmpty, isFalse);
      expect(ctrl.revertCount, revertsBefore);
      expect(ctrl.sentMessages, hasLength(sendsBefore));

      // 4. sendMessage filters unsendable attachments with WARN before queueing.
      backend.diagLogs.clear();
      await ctrl.sendMessage('queued without broken', attachments: [whitespaceOnly]);
      expect(ctrl.queuedMessages, hasLength(1));
      expect(ctrl.queuedMessages.single.attachments, isEmpty);
      expect(
        backend.diagLogs.any((w) => w.$1 == 'WARN' && w.$2 == 'SEND_MEDIA'),
        isTrue,
      );
    });

    testWidgets(
      'editPastUserMessage logs WARN when aborted with empty text and broken media',
      (tester) async {
        final backend = _ChatLowBackend();
        final ctrl = _ChatLowController(backend: backend);
        addTearDown(ctrl.dispose);
        await tester.runAsync(() async {
          await ctrl.initialize();
          await ctrl.selectConversation('conv-edit-dialog');
        });

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (ctx) => ElevatedButton(
                  onPressed: () => unawaited(
                    editPastUserMessage(
                      ctx,
                      ctrl,
                      const ChatStep(
                        index: 0,
                        kind: ChatStepKind.userInput,
                        rawType: 'CORTEX_STEP_TYPE_USER_INPUT',
                        status: 'CORTEX_STEP_STATUS_DONE',
                        text: '   ',
                        mediaBase64: [
                          PendingAttachment(
                            name: 'ws.png',
                            mimeType: 'image/png',
                            base64Data: '   ',
                          ),
                        ],
                      ),
                      () => true,
                    ),
                  ),
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Resend'));
        await tester.pumpAndSettle();

        expect(
          backend.diagLogs.any((w) => w.$1 == 'WARN' && w.$2 == 'EDIT_RESEND'),
          isTrue,
        );
        expect(ctrl.revertCount, 0);
        expect(ctrl.sentMessages, isEmpty);
      },
    );
  });

  group('CH-22', () {
    test('retry compares attachments by content', () async {
      var failSend = true;
      var history = <Map<String, dynamic>>[];
      final backend = _ChatLowBackend();
      final ctrl = _ChatLowController(
        backend: backend,
        handlers: {
          'GetCascadeTrajectorySteps': (_) async => {
            'status': 'CASCADE_RUN_STATUS_IDLE',
            'steps': history,
          },
          'SendUserCascadeMessage': (_) async {
            if (failSend) {
              throw TimeoutException('Send timed out');
            }
            return const {};
          },
        },
      );
      addTearDown(ctrl.dispose);
      await ctrl.initialize();
      await ctrl.selectConversation('conv-retry');

      // Use non-const instances with different filePath and MIME casing, identical content.
      final att1 = PendingAttachment(
        name: 'shot.png',
        mimeType: 'image/png',
        base64Data: String.fromCharCodes('AQID'.codeUnits),
        filePath: '/tmp/one.png',
      );
      final att1Copy = PendingAttachment(
        name: 'shot.png',
        mimeType: 'IMAGE/PNG',
        base64Data: String.fromCharCodes('AQID'.codeUnits),
        filePath: '/tmp/two.png',
      );
      expect(identical(att1, att1Copy), isFalse);

      await ctrl.sendMessage('same msg', attachments: [att1]);
      expect(ctrl.sentMessages, hasLength(1));
      expect(ctrl.queuedMessages, hasLength(1));

      // History now has the landed step; resending att1Copy must retry/reconcile instead of re-sending.
      history = [
        _userStepWithMedia('same msg', [att1.toMediaJson()]),
      ];
      await ctrl.sendMessage('same msg', attachments: [att1Copy]);
      await _waitUntil(
        () => ctrl.queuedMessages.isEmpty,
        reason: 'Resending equivalent attachment did not retry/reconcile queued send',
      );
      expect(ctrl.sentMessages, hasLength(1));

      // Attachments sharing the first 64 KiB but differing afterward must NOT match as retry.
      final prefix = List.filled(64 * 1024, 'A').join();
      final big1 = PendingAttachment(
        name: 'big.bin',
        mimeType: 'application/octet-stream',
        base64Data: '${prefix}BBBB',
      );
      final big2 = PendingAttachment(
        name: 'big.bin',
        mimeType: 'application/octet-stream',
        base64Data: '${prefix}CCCC',
      );
      history = const [];
      await ctrl.sendMessage('big msg', attachments: [big1]);
      expect(ctrl.sentMessages, hasLength(2));
      expect(ctrl.queuedMessages, hasLength(1));

      failSend = false;
      await ctrl.sendMessage(
        'big msg',
        attachments: [big2],
        forceImmediate: true,
      );
      expect(ctrl.sentMessages, hasLength(3));
      expect(ctrl.queuedMessages, hasLength(1));

      // Different name with identical bytes must NOT match as retry.
      await ctrl.selectConversation('conv-retry-name');
      failSend = true;
      await ctrl.sendMessage('name msg', attachments: [att1]);
      expect(ctrl.sentMessages, hasLength(4));
      expect(ctrl.queuedMessages, hasLength(1));
      final renamed = PendingAttachment(
        name: 'other.png',
        mimeType: 'image/png',
        base64Data: String.fromCharCodes('AQID'.codeUnits),
      );
      failSend = false;
      await ctrl.sendMessage(
        'name msg',
        attachments: [renamed],
        forceImmediate: true,
      );
      expect(ctrl.sentMessages, hasLength(5));
      expect(ctrl.queuedMessages, hasLength(1));

      // sendSplitMessageForId trims whitespace before matching unconfirmed sends.
      await ctrl.openSplitConversation('conv-split-trim');
      history = const [];
      failSend = true;
      await ctrl.sendSplitRaw('conv-split-trim', '  split msg  ');
      expect(ctrl.sentMessages, hasLength(6));
      expect(ctrl.splitQueuedMessages, hasLength(1));
      expect(ctrl.sentMessages.last['items'], [
        {'text': 'split msg'},
      ]);
      history = [
        _userStepWithMedia('split msg', const []),
      ];
      await ctrl.sendSplitRaw('conv-split-trim', 'split msg');
      await _waitUntil(
        () => ctrl.splitQueuedMessages.isEmpty,
        reason: 'Trimmed split retry should reconcile instead of re-sending',
      );
      expect(ctrl.sentMessages, hasLength(6));
    });
  });

  group('CH-26', () {
    test('formatTokenCount rounds at boundaries', () {
      expect(formatTokenCount(-5), '-5');
      expect(formatTokenCount(0), '0');
      expect(formatTokenCount(999), '999');
      // Keeps existing lowercase 'k' suffix required by widget_test.dart ('281k in · 4.3k out').
      expect(formatTokenCount(1000), '1.0k');
      expect(formatTokenCount(99949), '99.9k');
      expect(formatTokenCount(99950), '100k');
      expect(formatTokenCount(99960), '100k');
      expect(formatTokenCount(999499), '999k');
      expect(formatTokenCount(999500), '1.0M');
      expect(formatTokenCount(999950), '1.0M');
      expect(formatTokenCount(1000000), '1.0M');
    });
  });
}
