import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:agy_client/core/agy_controller.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/chat/attachments.dart';
import 'package:agy_client/ui/pages/chat/candidates.dart';
import 'package:agy_client/ui/pages/chat/input.dart';
import 'package:agy_client/ui/pages/chat/message_actions.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/composer_popovers.dart';
import 'package:agy_client/ui/widgets/model_picker_popover.dart';
import 'package:agy_client/ui/widgets/permission_picker_popover.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _ComposerAuditBackend extends FakeNativeBackend {
  _ComposerAuditBackend()
    : super(
        nativeLoaded: false,
        serverState: 'running',
        initialSettings: const ClientSettings(autoStartServer: false),
      );

  final List<({String method, Map<String, dynamic> body})> rpcCalls = [];
  final Map<String, Completer<({bool ok, Map<String, dynamic> data, String? error})>>
  _heldRequests = {};
  final Set<String> heldMethods = {};
  final Map<String, Completer<void>> methodRequested = {};

  bool failListEnvironmentsUnimplemented = false;
  bool failNextSend = false;
  bool failNextRevert = false;
  List<String> searchFilesResults = const [];
  List<Map<String, dynamic>> readDirEntries = const [];
  Map<String, dynamic> clipboard = const {'kind': 'none'};

  @override
  Map<String, dynamic> readClipboardMedia() => clipboard;

  List<Map<String, dynamic>> callsFor(String method) => [
    for (final call in rpcCalls)
      if (call.method == method) call.body,
  ];

  void holdMethod(String method) {
    heldMethods.add(method);
    methodRequested.putIfAbsent(method, Completer<void>.new);
  }

  void releaseMethod(
    String method, {
    bool ok = true,
    Map<String, dynamic> data = const {},
    String? error,
  }) {
    heldMethods.remove(method);
    final pending = _heldRequests.remove(method);
    if (pending != null && !pending.isCompleted) {
      pending.complete((ok: ok, data: data, error: error));
    }
  }

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    rpcCalls.add((method: method, body: Map<String, dynamic>.from(body)));

    void respond({
      required bool ok,
      Map<String, dynamic> data = const {},
      String? error,
    }) {
      enqueueEvent(
        CoreEvent(
          type: 'rpcResult',
          raw: {
            'type': 'rpcResult',
            'requestId': requestId,
            'ok': ok,
            'data': data,
            'error': ?error,
          },
        ),
      );
    }

    if (heldMethods.contains(method)) {
      final gate = Completer<({bool ok, Map<String, dynamic> data, String? error})>();
      _heldRequests[method] = gate;
      final reqSignal = methodRequested[method];
      if (reqSignal != null && !reqSignal.isCompleted) {
        reqSignal.complete();
      }
      unawaited(
        gate.future.then(
          (res) => respond(ok: res.ok, data: res.data, error: res.error),
        ),
      );
      return;
    }

    switch (method) {
      case 'ListEnvironments':
        if (failListEnvironmentsUnimplemented) {
          respond(ok: false, error: 'UNIMPLEMENTED: ListEnvironments');
          return;
        }
        respond(ok: true, data: {'environments': const []});
        return;
      case 'GetPermissionSettings':
        respond(
          ok: true,
          data: {'globalPreset': 'AGENT_PERMISSION_PRESET_AUTO'},
        );
        return;
      case 'ReadDir':
        respond(ok: true, data: {'entries': readDirEntries});
        return;
      case 'SearchFiles':
        final query = (body['query'] ?? '').toString();
        if (query == 'existing') {
          respond(
            ok: true,
            data: {'files': const ['file:///home/u/github/myrepo/existing.dart']},
          );
          return;
        }
        respond(ok: true, data: {'files': searchFilesResults});
        return;
      case 'RevertToCascadeStep':
        if (failNextRevert) {
          failNextRevert = false;
          respond(ok: false, error: 'revert failed');
          return;
        }
        respond(ok: true, data: const {});
        return;
      case 'SendUserCascadeMessage':
        if (failNextSend) {
          failNextSend = false;
          respond(ok: false, error: 'send failed');
          return;
        }
        respond(ok: true, data: const {});
        return;
      case 'StartCascade':
        respond(ok: true, data: {'cascadeId': 'new-1'});
        return;
      case 'GetCascadeTrajectorySteps':
        respond(ok: true, data: {'steps': const []});
        return;
      case 'GetAllCascadeTrajectories':
        respond(ok: true, data: {'trajectorySummaries': const {}});
        return;
      default:
        respond(ok: true, data: const {});
        return;
    }
  }
}

class _DraftInspectController extends HermeticTestController {
  _DraftInspectController({required super.backend});

  Map<(String, String), String> get rawDraftTexts => chatDrafts.draftTexts;

  Map<(String, String), List<PendingAttachment>> get rawDraftAttachments =>
      chatDrafts.draftAttachments;

  void switchActiveAccountForTest(String accountId) {
    updateClientSettings(settings.copyWith(activeAccountId: accountId));
    conversationState.conversationAccountRevision++;
  }
}

Widget _wrapApp(Widget child) => MaterialApp(
  theme: buildAgyTheme(
    brightness: Brightness.dark,
    seedColor: const Color(kAgyDefaultSeedArgb),
  ),
  home: Scaffold(body: child),
);

Widget _wrapComposer(
  AgyController controller, {
  bool isEmptyDraft = false,
  Future<void> Function(String, List<PendingAttachment>)? onSend,
}) => _wrapApp(
  Align(
    alignment: Alignment.bottomCenter,
    child: SizedBox(
      width: 720,
      child: ListenableBuilder(
        listenable: controller,
        builder: (_, _) => ChatComposer(
          controller: controller,
          isEmptyDraft: isEmptyDraft,
          onOpenPlugins: () {},
          onSend: onSend ?? (text, atts) => controller.sendMessage(
            text,
            attachments: atts,
          ),
        ),
      ),
    ),
  ),
);

Future<void> _waitFor(
  WidgetTester tester,
  bool Function() predicate, {
  Duration budget = const Duration(seconds: 10),
}) async {
  final sw = Stopwatch()..start();
  while (!predicate()) {
    if (sw.elapsed >= budget) {
      throw TimeoutException('Condition not met within $budget');
    }
    await tester.pump(const Duration(milliseconds: 20));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
  }
  await tester.pump();
}

Future<T> _pumpFuture<T>(
  WidgetTester tester,
  Future<T> future, {
  Duration budget = const Duration(seconds: 10),
}) async {
  var done = false;
  T? value;
  Object? error;
  StackTrace? stack;
  future.then(
    (v) {
      value = v;
      done = true;
    },
    onError: (Object e, StackTrace st) {
      error = e;
      stack = st;
      done = true;
    },
  );
  await _waitFor(tester, () => done, budget: budget);
  if (error != null) Error.throwWithStackTrace(error!, stack!);
  return value as T;
}

void main() {
  testWidgets('symbol provider filters by symbol: prefix', (tester) async {
    final tempDir = Directory.systemTemp.createTempSync('agy_uc8_');
    addTearDown(() {
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });
    final sourceFile = File('${tempDir.path}/sample.dart');
    final buf = StringBuffer();
    for (var i = 0; i < 14; i++) {
      buf.writeln('class FillerSymbol$i {}');
    }
    buf.writeln('class TargetSymbol {}');
    sourceFile.writeAsStringSync(buf.toString());

    final backend = _ComposerAuditBackend();
    final ctrl = HermeticTestController(backend: backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    await tester.runAsync(() => ctrl.openFile(sourceFile.uri.toString()));

    final providerMatches = matchingMentions(ctrl, 'sym');
    final symProvider = providerMatches.firstWhere((m) => m.label == 'symbol');
    expect(symProvider.insertText, '@symbol:');
    expect(symProvider.subtitle.toLowerCase(), contains('open file'));
    expect(symProvider.subtitle.toLowerCase(), isNot(contains('in workspace')));

    final prefixMatches = matchingMentions(ctrl, 'symbol:');
    expect(prefixMatches, isNotEmpty);
    expect(prefixMatches.every((m) => m.category == 'Symbol'), isTrue);

    final filtered = matchingMentions(ctrl, 'symbol:Target');
    expect(filtered.map((m) => m.label), ['TargetSymbol']);
    expect(filtered.every((m) => m.category == 'Symbol'), isTrue);

    await tester.pumpWidget(_wrapComposer(ctrl));
    await tester.pump();

    final field = find.byType(TextField);
    await tester.enterText(field, '@sym');
    await tester.pump();
    await tester.tap(find.byType(EditableText));
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();

    expect(tester.widget<TextField>(field).controller!.text, '@symbol:');
    expect(find.text('FillerSymbol0'), findsOneWidget);

    await tester.enterText(field, '@symbol:Target');
    await tester.pump();
    expect(find.text('TargetSymbol'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('revert dialog mentions file changes and edit survives navigation', (
    tester,
  ) async {
    final backend = _ComposerAuditBackend();
    final ctrl = HermeticTestController(backend: backend);
    addTearDown(ctrl.dispose);
    await _pumpFuture(tester, ctrl.initialize());
    await _pumpFuture(tester, ctrl.selectConversation('conv-a'));

    var mountedFlag = true;
    await tester.pumpWidget(
      _wrapApp(
        Builder(
          builder: (ctx) => Column(
            children: [
              ElevatedButton(
                onPressed: () => unawaited(
                  confirmRevert(ctx, ctrl, 2, () => mountedFlag),
                ),
                child: const Text('Open revert'),
              ),
              ElevatedButton(
                onPressed: () => unawaited(
                  editPastUserMessage(
                    ctx,
                    ctrl,
                    const ChatStep(
                      index: 1,
                      kind: ChatStepKind.userInput,
                      rawType: 'CORTEX_STEP_TYPE_USER_INPUT',
                      status: 'DONE',
                      text: 'Original',
                    ),
                    () => mountedFlag,
                  ),
                ),
                child: const Text('Open edit'),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump();

    // 1. Revert dialog warns about file changes.
    await tester.tap(find.text('Open revert'));
    await tester.pumpAndSettle();
    expect(find.textContaining('file changes'), findsWidgets);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    // 2. Edit dialog warns about removing later turns and is not barrier-dismissible.
    await tester.tap(find.text('Open edit'));
    await tester.pumpAndSettle();
    expect(find.textContaining('later turns'), findsWidgets);
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(find.text('Edit & Resend Message'), findsOneWidget);

    // 3. Edit survives widget unmount during RevertToCascadeStep RPC.
    backend.holdMethod('RevertToCascadeStep');
    await tester.enterText(find.byType(TextFormField), 'Edited text');
    await tester.tap(find.text('Resend'));
    await tester.pump();
    await _waitFor(
      tester,
      () => backend.methodRequested['RevertToCascadeStep']?.isCompleted == true,
    );
    mountedFlag = false;
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();

    backend.releaseMethod('RevertToCascadeStep', ok: true);
    await _waitFor(
      tester,
      () => backend.callsFor('SendUserCascadeMessage').isNotEmpty,
    );
    final sentItems =
        backend.callsFor('SendUserCascadeMessage').single['items'] as List;
    expect((sentItems.single as Map)['text'], 'Edited text');

    // 4. Failed revert saves edited text into conversation draft.
    mountedFlag = true;
    await tester.pumpWidget(
      _wrapApp(
        Builder(
          builder: (ctx) => ElevatedButton(
            onPressed: () => unawaited(
              editPastUserMessage(
                ctx,
                ctrl,
                const ChatStep(
                  index: 1,
                  kind: ChatStepKind.userInput,
                  rawType: 'CORTEX_STEP_TYPE_USER_INPUT',
                  status: 'DONE',
                  text: 'Second original',
                ),
                () => mountedFlag,
              ),
            ),
            child: const Text('Open edit 2'),
          ),
        ),
      ),
    );
    await tester.pump();
    backend.failNextRevert = true;
    await tester.tap(find.text('Open edit 2'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField), 'Keep this draft');
    await tester.tap(find.text('Resend'));
    await _waitFor(
      tester,
      () => ctrl.getDraftText('conv-a') == 'Keep this draft',
    );
    expect(ctrl.getDraftText('conv-a'), 'Keep this draft');
  });

  testWidgets('local permission preset resets on conversation switch', (
    tester,
  ) async {
    final backend = _ComposerAuditBackend();
    final ctrl = HermeticTestController(backend: backend);
    addTearDown(ctrl.dispose);
    await _pumpFuture(tester, ctrl.initialize());
    await _pumpFuture(tester, ctrl.selectConversation('conv-a'));

    await _pumpFuture(
      tester,
      ctrl.setPermissionPreset('AGENT_PERMISSION_PRESET_TURBO'),
    );
    expect(ctrl.effectivePermissionPreset, 'AGENT_PERMISSION_PRESET_TURBO');

    await _pumpFuture(tester, ctrl.selectConversation('conv-b'));
    expect(ctrl.effectivePermissionPreset, ctrl.globalPermissionPreset);
    expect(ctrl.effectivePermissionPreset, 'AGENT_PERMISSION_PRESET_AUTO');

    await _pumpFuture(tester, ctrl.sendMessage('hi from b'));
    final body = backend.callsFor('SendUserCascadeMessage').single;
    final perm =
        (((body['cascadeConfig'] as Map)['plannerConfig'] as Map)['toolConfig']
                as Map)['permissionConfig']
            as Map;
    expect(
      perm['effectivePermissionPreset'],
      'AGENT_PERMISSION_PRESET_AUTO',
    );
  });

  testWidgets(
    'remote environment is disabled with reason when cloud is unavailable',
    (tester) async {
      String? picked;
      await tester.pumpWidget(
        _wrapApp(
          Center(
            child: EnvironmentPickerButton(
              isCloud: false,
              cloudAvailable: false,
              cloudUnavailableReason: 'Standalone local LS',
              onSelected: (mode) => picked = mode,
            ),
          ),
        ),
      );
      await tester.tap(find.text('This Computer'));
      await tester.pumpAndSettle();

      expect(find.text('Standalone local LS'), findsOneWidget);
      await tester.tap(find.text('Remote'));
      await tester.pumpAndSettle();
      expect(picked, isNull);

      final backend = _ComposerAuditBackend()
        ..failListEnvironmentsUnimplemented = true;
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);
      await _pumpFuture(tester, ctrl.initialize());
      await _pumpFuture(tester, ctrl.refreshCloudEnvironments());
      expect(ctrl.cloudUnavailableReason, isNotNull);

      await tester.pumpWidget(_wrapComposer(ctrl, isEmptyDraft: true));
      await tester.pump();
      await tester.tap(find.text('This Computer'));
      await tester.pumpAndSettle();

      expect(find.textContaining('standalone local language_server'), findsOneWidget);
      await tester.tap(find.text('Remote'));
      await tester.pumpAndSettle();
      expect(ctrl.isCloudMode, isFalse);
    },
  );

  testWidgets(
    'file mentions rank exact name first and search the workspace index',
    (tester) async {
      final backend = _ComposerAuditBackend()
        ..readDirEntries = [
          for (var i = 0; i < 20; i++)
            {
              'uri': 'file:///home/u/github/myrepo/file_$i.dart',
              'name': 'file_$i.dart',
              'isDir': false,
            },
          {
            'uri': 'file:///home/u/My%20Project/notes.md',
            'name': 'notes.md',
            'isDir': false,
          },
        ]
        ..searchFilesResults = const [
          'file:///home/u/github/My%20Project/lib/main.dart',
        ];
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);
      await _pumpFuture(tester, ctrl.initialize());
      await _pumpFuture(tester, ctrl.openWorkspace('file:///home/u/github/myrepo'));
      expect(ctrl.dirEntries.length, 21);

      // Exact context name 'git' must outrank 20 files whose path contains '/github/'.
      final gitMatches = matchingMentions(ctrl, 'git');
      expect(gitMatches, isNotEmpty);
      expect(gitMatches.first.label, 'git');

      // Space in file path must be quoted.
      final spaceMatches = matchingMentions(ctrl, 'notes.md');
      expect(spaceMatches.first.insertText, '@"/home/u/My Project/notes.md"');

      // Pre-populate searchResults so we prove mentions do not clobber it.
      await _pumpFuture(tester, ctrl.searchFilesInWorkspace('existing'));
      expect(ctrl.searchResults, ['file:///home/u/github/myrepo/existing.dart']);

      await tester.pumpWidget(_wrapComposer(ctrl));
      await tester.pump();
      final field = find.byType(TextField);
      await tester.enterText(field, '@main.dart');
      await _waitFor(tester, () => find.text('main.dart').evaluate().isNotEmpty);

      expect(ctrl.searchResults, ['file:///home/u/github/myrepo/existing.dart']);
      await tester.tap(find.byType(EditableText));
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(
        tester.widget<TextField>(field).controller!.text,
        '@"/home/u/github/My Project/lib/main.dart" ',
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );

  testWidgets(
    'send button shows queue state when a failed message blocks the queue',
    (tester) async {
      final backend = _ComposerAuditBackend()..failNextSend = true;
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);
      await _pumpFuture(tester, ctrl.initialize());
      await _pumpFuture(tester, ctrl.selectConversation('conv-a'));

      // Keep a non-empty draft so the failed send lands in queuedMessages with error != null.
      ctrl.setDraftText('conv-a', 'draft keeping failure in queue');
      await _pumpFuture(tester, ctrl.sendMessage('will fail'));
      expect(ctrl.queuedMessages, hasLength(1));
      expect(ctrl.queuedMessages.first.error, isNotNull);
      expect(ctrl.activeGenerating, isFalse);

      await tester.pumpWidget(_wrapComposer(ctrl));
      await tester.pump();

      expect(find.byKey(const ValueKey('btn_queue')), findsOneWidget);
      expect(find.byIcon(Symbols.schedule_send_rounded), findsOneWidget);
      expect(
        find.byTooltip(RegExp(r'blocked by failed message', caseSensitive: false)),
        findsOneWidget,
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );

  testWidgets(
    'attachments encode off the ui isolate, unknown extension is octet-stream, duplicates are skipped',
    (tester) async {
      debugLastEncodeControlPort = null;
      final tempDir = Directory.systemTemp.createTempSync('agy_uc12_');
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });
      final archive = File('${tempDir.path}/data.zip')
        ..writeAsBytesSync([1, 2, 3, 4]);
      final video = File('${tempDir.path}/clip.mp4')
        ..writeAsBytesSync([5, 6, 7, 8]);
      final dupCopy = File('${tempDir.path}/data_copy.zip')
        ..writeAsBytesSync([1, 2, 3, 4]);

      final result = await tester.runAsync(
        () => readPendingAttachmentsDetailed([
          archive.path,
          archive.path,
          dupCopy.path,
          video.path,
        ]),
      );
      expect(result, isNotNull);
      expect(result!.added.map((a) => a.name).toList(), ['data.zip', 'clip.mp4']);
      expect(result.added[0].mimeType, 'application/octet-stream');
      expect(result.added[1].mimeType, 'application/octet-stream');
      expect(result.added[0].base64Data, base64Encode([1, 2, 3, 4]));

      // Draft deduplication prevents duplicate additions.
      final backend = _ComposerAuditBackend();
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);
      await _pumpFuture(tester, ctrl.initialize());
      final target = ctrl.captureChatDraft();
      ctrl.addChatDraftAttachments(target, [result.added[0]]);
      ctrl.addChatDraftAttachments(target, [result.added[0]]);
      expect(ctrl.getDraftAttachments(null), hasLength(1));

      // Unknown extension in pendingAttachmentFromBytes uses octet-stream.
      final fromBytes = pendingAttachmentFromBytes(
        name: 'bundle.docx',
        bytes: Uint8List.fromList([9, 10]),
      );
      expect(fromBytes?.mimeType, 'application/octet-stream');

      // Oversized pasted image is rejected and duplicate pasted image is skipped.
      await tester.pumpWidget(_wrapComposer(ctrl));
      await tester.pump();
      await tester.tap(find.byType(EditableText));
      await tester.pump();

      final hugeBytes = Uint8List(kMaxAttachmentBytes + 1);
      backend.clipboard = {
        'kind': 'image',
        'mimeType': 'image/png',
        'base64Data': base64Encode(hugeBytes),
      };
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      try {
        await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
      } finally {
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      }
      await tester.pump();
      expect(ctrl.getDraftAttachments(null), hasLength(1));
      expect(ctrl.inAppNotice, 'Attachment exceeds 15 MB limit');

      // Base64 encoding runs off the caller isolate.
      expect(debugLastEncodeControlPort, isNotNull);
      expect(debugLastEncodeControlPort, isNot(Isolate.current.controlPort));

      // Duplicate pasted image is skipped.
      final validPngB64 = base64Encode([0x89, 0x50, 0x4E, 0x47]);
      backend.clipboard = {
        'kind': 'image',
        'mimeType': 'image/png',
        'base64Data': validPngB64,
      };
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      try {
        await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
      } finally {
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      }
      await tester.pump();
      expect(ctrl.getDraftAttachments(null), hasLength(2));
      expect(ctrl.inAppNotice, 'Skipped duplicate attachment');

      // Total attachment size limit is enforced across existing + new files.
      final part1 = File('${tempDir.path}/part1.bin')
        ..writeAsBytesSync(Uint8List(6));
      final part2 = File('${tempDir.path}/part2.bin')
        ..writeAsBytesSync(Uint8List(6));
      final totalRes = await tester.runAsync(
        () => readPendingAttachmentsDetailed(
          [part1.path, part2.path],
          maxTotalBytes: 10,
        ),
      );
      expect(totalRes, isNotNull);
      expect(totalRes!.added.map((a) => a.name).toList(), ['part1.bin']);
      expect(totalRes.skippedTotalLimit, 1);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );

  testWidgets(
    'confirmRevert offers conversation-only vs files and switching chats during edit preserves draft',
    (tester) async {
      final backend = _ComposerAuditBackend();
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);
      await _pumpFuture(tester, ctrl.initialize());
      await _pumpFuture(tester, ctrl.selectConversation('conv-a'));

      await tester.pumpWidget(
        _wrapApp(
          Builder(
            builder: (ctx) => Column(
              children: [
                ElevatedButton(
                  onPressed: () => unawaited(
                    confirmRevert(ctx, ctrl, 3, () => true),
                  ),
                  child: const Text('Open revert'),
                ),
                ElevatedButton(
                  onPressed: () => unawaited(
                    editPastUserMessage(
                      ctx,
                      ctrl,
                      const ChatStep(
                        index: 1,
                        kind: ChatStepKind.userInput,
                        rawType: 'CORTEX_STEP_TYPE_USER_INPUT',
                        status: 'DONE',
                        text: 'Old msg',
                      ),
                      () => true,
                    ),
                  ),
                  child: const Text('Open edit'),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.text('Open revert'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Conversation only'));
      await _waitFor(
        tester,
        () => backend.callsFor('RevertToCascadeStep').length == 1,
      );
      expect(
        backend.callsFor('RevertToCascadeStep').single['conversationOnly'],
        isTrue,
      );

      await tester.tap(find.text('Open revert'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Revert'));
      await _waitFor(
        tester,
        () => backend.callsFor('RevertToCascadeStep').length == 2,
      );
      expect(
        backend.callsFor('RevertToCascadeStep').last['conversationOnly'],
        isFalse,
      );

      // Switching conversation while RevertToCascadeStep is in flight saves edited text to conv-a draft.
      backend.holdMethod('RevertToCascadeStep');
      await tester.tap(find.text('Open edit'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextFormField), 'Saved across switch');
      await tester.tap(find.text('Resend'));
      await _waitFor(
        tester,
        () => backend.methodRequested['RevertToCascadeStep']?.isCompleted == true,
      );
      await _pumpFuture(tester, ctrl.selectConversation('conv-b'));
      backend.releaseMethod('RevertToCascadeStep', ok: true);
      await _waitFor(
        tester,
        () => ctrl.getDraftText('conv-a') == 'Saved across switch',
      );
      expect(ctrl.getDraftText('conv-a'), 'Saved across switch');
      expect(backend.callsFor('SendUserCascadeMessage'), isEmpty);

      // EnvironmentPickerButton allows selecting Remote when cloudAvailable is true.
      String? picked;
      await tester.pumpWidget(
        _wrapApp(
          Center(
            child: EnvironmentPickerButton(
              isCloud: false,
              cloudAvailable: true,
              onSelected: (mode) => picked = mode,
            ),
          ),
        ),
      );
      await tester.tap(find.text('This Computer'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Remote'));
      await tester.pumpAndSettle();
      expect(picked, 'cloud');
    },
  );

  testWidgets(
    'profile switch during held revert keeps recovery draft on source account only',
    (tester) async {
      final backend = _ComposerAuditBackend();
      final ctrl = _DraftInspectController(backend: backend);
      addTearDown(ctrl.dispose);
      await _pumpFuture(tester, ctrl.initialize());
      ctrl.updateClientSettings(
        ctrl.settings.copyWith(
          accounts: const [
            AccountProfile(
              id: 'default',
              appDataDir: 'antigravity',
              label: 'Default',
              isolated: false,
            ),
            AccountProfile(
              id: 'acct-b',
              appDataDir: 'antigravity-b',
              label: 'Account B',
              isolated: true,
            ),
          ],
        ),
      );
      await _pumpFuture(tester, ctrl.selectConversation('conv-a'));

      const att1 = PendingAttachment(
        name: 'shot.png',
        mimeType: 'image/png',
        base64Data: 'AAAA',
        filePath: '/tmp/dir/../shot.png',
      );
      const att1Dup = PendingAttachment(
        name: 'shot.png',
        mimeType: 'image/png',
        base64Data: 'BBBB',
        filePath: '/tmp/shot.png',
      );
      // Pre-seed normalized duplicate on source account draft.
      final sourceKey = ('default', 'chat/conv-a');
      ctrl.rawDraftAttachments[sourceKey] = [att1Dup];

      backend.holdMethod('RevertToCascadeStep');
      final editFuture = ctrl.editAndResendMessage(
        cascadeId: 'conv-a',
        stepIndex: 1,
        text: 'Account A edit',
        attachments: [att1],
      );
      await _waitFor(
        tester,
        () => backend.methodRequested['RevertToCascadeStep']?.isCompleted == true,
      );

      // Switch to account B while revert is in flight.
      ctrl.switchActiveAccountForTest('acct-b');
      backend.releaseMethod('RevertToCascadeStep', ok: true);
      final ok = await _pumpFuture(tester, editFuture);

      expect(ok, isFalse);
      // Must stay on account A's draft key, never leak to account B.
      expect(ctrl.rawDraftTexts[('acct-b', 'chat/conv-a')], isNull);
      expect(ctrl.rawDraftAttachments[('acct-b', 'chat/conv-a')], isNull);
      expect(ctrl.rawDraftTexts[sourceKey], 'Account A edit');
      // Normalized filePath deduplicates /tmp/dir/../shot.png against /tmp/shot.png.
      expect(ctrl.rawDraftAttachments[sourceKey], hasLength(1));

      // Also verify draft attachment dedup normalizes filePath.
      final draftTarget = ctrl.captureChatDraft();
      ctrl.addChatDraftAttachments(draftTarget, [att1Dup]);
      ctrl.addChatDraftAttachments(draftTarget, [att1]);
      expect(ctrl.getDraftAttachments(draftTarget.cascadeId), hasLength(1));

      // Also verify edit dialog switching chats while open saves to original conversation.
      ctrl.switchActiveAccountForTest('default');
      await _pumpFuture(tester, ctrl.selectConversation('conv-a'));
      await tester.pumpWidget(
        _wrapApp(
          Builder(
            builder: (ctx) => ElevatedButton(
              onPressed: () => unawaited(
                editPastUserMessage(
                  ctx,
                  ctrl,
                  const ChatStep(
                    index: 2,
                    kind: ChatStepKind.userInput,
                    rawType: 'CORTEX_STEP_TYPE_USER_INPUT',
                    status: 'DONE',
                    text: 'Dialog msg',
                  ),
                  () => true,
                ),
              ),
              child: const Text('Open dialog'),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.tap(find.text('Open dialog'));
      await tester.pumpAndSettle();
      await _pumpFuture(tester, ctrl.selectConversation('conv-b'));
      await tester.enterText(find.byType(TextFormField), 'Saved after dialog switch');
      await tester.tap(find.text('Resend'));
      await _waitFor(
        tester,
        () => ctrl.rawDraftTexts[('default', 'chat/conv-a')] == 'Saved after dialog switch\nAccount A edit',
      );
      expect(
        ctrl.rawDraftTexts[('default', 'chat/conv-a')],
        'Saved after dialog switch\nAccount A edit',
      );
    },
  );

  testWidgets(
    'draft promotion preserves local permission preset while conversation switch and startNewDraft clear it',
    (tester) async {
      final backend = _ComposerAuditBackend();
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);
      await _pumpFuture(tester, ctrl.initialize());

      // 1. Set TURBO on new draft (activeCascadeId == null) and send message 1 -> promotes null -> new-1.
      await _pumpFuture(
        tester,
        ctrl.setPermissionPreset('AGENT_PERMISSION_PRESET_TURBO'),
      );
      expect(ctrl.activeCascadeId, isNull);
      expect(ctrl.effectivePermissionPreset, 'AGENT_PERMISSION_PRESET_TURBO');

      await _pumpFuture(tester, ctrl.sendMessage('first from draft'));
      expect(ctrl.activeCascadeId, 'new-1');
      expect(ctrl.effectivePermissionPreset, 'AGENT_PERMISSION_PRESET_TURBO');

      // Message 2 in the promoted conversation keeps TURBO.
      await _pumpFuture(
        tester,
        ctrl.sendMessage('second in new-1', forceImmediate: true),
      );
      final sendCalls = backend.callsFor('SendUserCascadeMessage');
      expect(sendCalls, hasLength(2));
      for (final call in sendCalls) {
        final perm =
            (((call['cascadeConfig'] as Map)['plannerConfig'] as Map)['toolConfig']
                    as Map)['permissionConfig']
                as Map;
        expect(perm['effectivePermissionPreset'], 'AGENT_PERMISSION_PRESET_TURBO');
      }

      // 2. Real conversation switch clears local preset.
      await _pumpFuture(tester, ctrl.selectConversation('conv-b'));
      expect(ctrl.effectivePermissionPreset, 'AGENT_PERMISSION_PRESET_AUTO');

      // 3. startNewDraft clears local preset.
      await _pumpFuture(
        tester,
        ctrl.setPermissionPreset('AGENT_PERMISSION_PRESET_TURBO'),
      );
      ctrl.startNewDraft();
      expect(ctrl.effectivePermissionPreset, 'AGENT_PERMISSION_PRESET_AUTO');

      // 4. EnvironmentPickerButton disables Remote when cloudUnavailableReason is non-empty even if cloudAvailable is true.
      String? picked;
      await tester.pumpWidget(
        _wrapApp(
          Center(
            child: EnvironmentPickerButton(
              isCloud: false,
              cloudAvailable: true,
              cloudUnavailableReason: 'No capsules configured',
              onSelected: (mode) => picked = mode,
            ),
          ),
        ),
      );
      await tester.tap(find.text('This Computer'));
      await tester.pumpAndSettle();
      expect(find.text('No capsules configured'), findsOneWidget);
      await tester.tap(find.text('Remote'));
      await tester.pumpAndSettle();
      expect(picked, isNull);
    },
  );

  test(
    'mentionFilePathFromUri keeps POSIX remote URIs and Windows drive URIs distinct',
    () {
      final posixPath = mentionFilePathFromUri(
        'file:///home/u/My%20Project/notes.md',
        windows: true,
      );
      expect(posixPath, '/home/u/My Project/notes.md');
      expect(formatMentionPath(posixPath), '@"/home/u/My Project/notes.md"');

      final winPath = mentionFilePathFromUri(
        'file:///C:/My%20Project/notes.md',
        windows: true,
      );
      expect(winPath, r'C:\My Project\notes.md');
      expect(formatMentionPath(winPath), r'@"C:\My Project\notes.md"');
    },
  );

  testWidgets(
    'ChatComposer omits legacy Fast/Planning planner toggle (Antigravity 2.0 parity)',
    (tester) async {
      final backend = _ComposerAuditBackend();
      final ctrl = HermeticTestController(backend: backend);
      addTearDown(ctrl.dispose);
      await _pumpFuture(tester, ctrl.initialize());
      await _pumpFuture(tester, ctrl.selectConversation('conv-a'));

      await tester.pumpWidget(_wrapComposer(ctrl));
      await tester.pump();

      expect(find.byType(ModelPickerButton), findsOneWidget);
      expect(find.byType(PermissionPickerButton), findsOneWidget);
      expect(find.text('Fast'), findsNothing);
      expect(find.text('Planning'), findsNothing);
      expect(find.byIcon(Symbols.bolt_rounded), findsNothing);
      expect(find.byIcon(Symbols.architecture_rounded), findsNothing);
    },
  );
}
