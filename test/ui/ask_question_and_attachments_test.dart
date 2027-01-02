import 'dart:convert';
import 'dart:io';
import 'dart:ui' show Tristate;

import 'package:agy_client/core/agy_controller.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/chat/attachments.dart';
import 'package:agy_client/ui/pages/chat/input.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/chat_step_card.dart';
import 'package:agy_client/ui/widgets/composer_popovers.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

class _ClipboardBackend extends FakeNativeBackend {
  _ClipboardBackend()
    : super(
        nativeLoaded: false,
        serverState: 'running',
        initialSettings: const ClientSettings(autoStartServer: false),
      );

  Map<String, dynamic> clipboard = const {'kind': 'none'};

  @override
  Map<String, dynamic> readClipboardMedia() => clipboard;
}

class _TestController extends HermeticTestController {
  _TestController({required super.backend});

  @override
  Future<void> refreshWslDistros() async {}
}

base class _FakePlatformFile extends PlatformFile {
  _FakePlatformFile(this.uri, this.name);

  @override
  final Uri uri;

  @override
  final String name;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ControllableFilePicker extends FilePickerPlatform {
  List<PlatformFile> files = const [];
  bool shouldThrow = false;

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
  }) async {
    if (shouldThrow) {
      throw StateError('file picker unavailable');
    }
    return files;
  }

  @override
  Future<String?> getDirectoryPath({
    String? dialogTitle,
    String? initialDirectory,
    AndroidOptions androidOptions = const AndroidOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async {
    throw StateError('directory picker unavailable');
  }
}

class _ThrowingFilePicker extends FilePickerPlatform {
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
  }) async {
    throw StateError('org.freedesktop.portal.FileChooser unavailable');
  }

  @override
  Future<String?> getDirectoryPath({
    String? dialogTitle,
    String? initialDirectory,
    AndroidOptions androidOptions = const AndroidOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async {
    throw StateError('org.freedesktop.portal.FileChooser unavailable');
  }
}

Widget _wrapStepCard(
  ChatStep step, {
  required void Function(List<Map<String, dynamic>> responses, {bool cancelled})
  onSubmit,
  double width = 640,
}) => MaterialApp(
  theme: buildAgyTheme(
    brightness: Brightness.dark,
    seedColor: const Color(kAgyDefaultSeedArgb),
  ),
  home: Scaffold(
    body: Center(
      child: SizedBox(
        width: width,
        child: SingleChildScrollView(
          child: ChatStepCard(
            step: step,
            showThinking: false,
            codeFontSize: 13,
            onSubmitAskQuestion: onSubmit,
          ),
        ),
      ),
    ),
  ),
);

Widget _wrapComposer(AgyController controller) => MaterialApp(
  theme: buildAgyTheme(
    brightness: Brightness.dark,
    seedColor: const Color(kAgyDefaultSeedArgb),
  ),
  home: Scaffold(
    body: Align(
      alignment: Alignment.bottomCenter,
      child: SizedBox(
        width: 720,
        child: ChatComposer(
          controller: controller,
          isEmptyDraft: false,
          onOpenPlugins: () {},
          onSend: (_, _) async {},
        ),
      ),
    ),
  ),
);

Future<void> _waitFor(
  WidgetTester tester,
  bool Function() predicate, {
  int maxTurns = 80,
}) async {
  for (var i = 0; i < maxTurns; i++) {
    await tester.pump();
    if (predicate()) return;
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
  }
  await tester.pump();
}

void main() {
  group('AskQuestion option resolution and selection', () {
    testWidgets('single-select switches choice and submits exact option id', (
      tester,
    ) async {
      List<Map<String, dynamic>>? submitted;
      bool? wasCancelled;

      final step = ChatStep.fromJson(4, {
        'type': 'CORTEX_STEP_TYPE_ASK_QUESTION',
        'status': 'CORTEX_STEP_STATUS_WAITING',
        'requestedInteraction': {
          'askQuestion': {
            'questions': [
              {
                'question': 'Pick a target',
                'options': [
                  {'id': 'a', 'text': 'Linux'},
                  {'id': 'b', 'text': 'Windows'},
                ],
                'isMultiSelect': false,
              },
            ],
          },
        },
      });

      expect(step.title, 'Question');
      expect(step.waitingForInteraction, isTrue);

      await tester.pumpWidget(
        _wrapStepCard(
          step,
          onSubmit: (responses, {bool cancelled = false}) {
            submitted = responses;
            wasCancelled = cancelled;
          },
        ),
      );

      await tester.tap(find.text('Linux'));
      await tester.pump();
      await tester.tap(find.text('Windows'));
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, 'Submit'));
      await tester.pump();

      expect(wasCancelled, isFalse);
      expect(submitted, isNotNull);
      expect(submitted!.single['selectedOptionIds'], ['b']);
      expect(submitted!.single['skipped'], isFalse);
      expect(submitted!.single['options'], [
        {'id': 'a', 'text': 'Linux'},
        {'id': 'b', 'text': 'Windows'},
      ]);
      expect(submitted!.single['isMultiSelect'], isFalse);
    });

    testWidgets('empty id options do not collide when selected', (
      tester,
    ) async {
      List<Map<String, dynamic>>? submitted;

      final step = ChatStep.fromJson(5, {
        'type': 'CORTEX_STEP_TYPE_ASK_QUESTION',
        'status': 'CORTEX_STEP_STATUS_WAITING',
        'requestedInteraction': {
          'askQuestion': {
            'questions': [
              {
                'question': 'Choose one',
                'options': [
                  {'id': '', 'text': 'Alpha'},
                  {'id': '', 'text': 'Beta'},
                ],
              },
            ],
          },
        },
      });

      await tester.pumpWidget(
        _wrapStepCard(
          step,
          onSubmit: (responses, {bool cancelled = false}) {
            submitted = responses;
          },
        ),
      );

      final semanticsHandle = tester.ensureSemantics();
      try {
        await tester.tap(find.text('Alpha'));
        await tester.pump();
        final alphaSemantics = tester.getSemantics(
          find.bySemanticsLabel('Alpha'),
        );
        final betaSemantics = tester.getSemantics(
          find.bySemanticsLabel('Beta'),
        );
        expect(alphaSemantics.flagsCollection.isSelected, Tristate.isTrue);
        expect(betaSemantics.flagsCollection.isSelected, Tristate.isFalse);
      } finally {
        semanticsHandle.dispose();
      }

      await tester.tap(find.text('Beta'));
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, 'Submit'));
      await tester.pump();

      expect(submitted!.single['selectedOptionIds'], ['Beta']);
      expect(submitted!.single['skipped'], isFalse);
    });

    testWidgets('plain string options render and select cleanly', (
      tester,
    ) async {
      List<Map<String, dynamic>>? submitted;

      final step = ChatStep.fromJson(6, {
        'type': 'CORTEX_STEP_TYPE_ASK_QUESTION',
        'status': 'CORTEX_STEP_STATUS_WAITING',
        'requestedInteraction': {
          'askQuestion': {
            'questions': [
              {
                'question': 'Proceed?',
                'options': ['Yes', 'No'],
              },
            ],
          },
        },
      });

      await tester.pumpWidget(
        _wrapStepCard(
          step,
          onSubmit: (responses, {bool cancelled = false}) {
            submitted = responses;
          },
        ),
      );

      await tester.tap(find.text('Yes'));
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, 'Submit'));
      await tester.pump();

      expect(submitted!.single['selectedOptionIds'], ['Yes']);
    });

    testWidgets('multi-select supports both camelCase and snake_case flags', (
      tester,
    ) async {
      List<Map<String, dynamic>>? submitted;

      final step = ChatStep.fromJson(7, {
        'type': 'CORTEX_STEP_TYPE_ASK_QUESTION',
        'status': 'CORTEX_STEP_STATUS_WAITING',
        'requestedInteraction': {
          'askQuestion': {
            'questions': [
              {
                'question': 'Select features (camel)',
                'isMultiSelect': true,
                'options': [
                  {'id': 'c1', 'text': 'One'},
                  {'id': 'c2', 'text': 'Two'},
                ],
              },
              {
                'question': 'Select features (snake)',
                'is_multi_select': true,
                'options': [
                  {'id': 's1', 'text': 'Three'},
                  {'id': 's2', 'text': 'Four'},
                ],
              },
            ],
          },
        },
      });

      await tester.pumpWidget(
        _wrapStepCard(
          step,
          onSubmit: (responses, {bool cancelled = false}) {
            submitted = responses;
          },
        ),
      );

      await tester.tap(find.text('One'));
      await tester.tap(find.text('Two'));
      await tester.tap(find.text('Three'));
      await tester.tap(find.text('Four'));
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, 'Submit'));
      await tester.pump();

      expect(submitted![0]['selectedOptionIds'], ['c1', 'c2']);
      expect(submitted![1]['selectedOptionIds'], ['s1', 's2']);
      expect(submitted![0]['isMultiSelect'], isTrue);
      expect(submitted![1]['isMultiSelect'], isTrue);
    });

    test('resolves fallback from raw.askQuestion and toolCall.argumentsJson', () {
      final rawFallbackStep = ChatStep.fromJson(8, {
        'type': 'CORTEX_STEP_TYPE_ASK_QUESTION',
        'status': 'CORTEX_STEP_STATUS_WAITING',
        'requestedInteraction': {'askQuestion': <String, dynamic>{}},
        'askQuestion': {
          'questions': [
            {
              'question': 'From raw',
              'options': [
                {'id': 'r1', 'text': 'Raw option'},
              ],
            },
          ],
        },
      });
      final rawSpec = resolveAskQuestionSpec(rawFallbackStep);
      expect(rawSpec, isNotNull);
      expect(rawSpec!.questions.single.question, 'From raw');
      expect(rawSpec.questions.single.options.single.payloadId, 'r1');

      final argsFallbackStep = ChatStep.fromJson(9, {
        'type': 'CORTEX_STEP_TYPE_ASK_QUESTION',
        'status': 'CORTEX_STEP_STATUS_WAITING',
        'metadata': {
          'toolCall': {
            'name': 'ask_question',
            'argumentsJson': jsonEncode({
              'questions': [
                {
                  'question': 'From tool args',
                  'options': [
                    {'id': 't1', 'text': 'Tool option'},
                  ],
                },
              ],
            }),
          },
        },
      });
      final argsSpec = resolveAskQuestionSpec(argsFallbackStep);
      expect(argsSpec, isNotNull);
      expect(argsSpec!.questions.single.question, 'From tool args');
      expect(argsSpec.questions.single.options.single.payloadId, 't1');

      final emptyAskStep = ChatStep.fromJson(10, {
        'type': 'CORTEX_STEP_TYPE_ASK_QUESTION',
        'status': 'CORTEX_STEP_STATUS_WAITING',
        'requestedInteraction': {'askQuestion': <String, dynamic>{}},
      });
      final emptySpec = resolveAskQuestionSpec(emptyAskStep);
      expect(emptySpec, isNotNull);
      expect(emptySpec!.questions, isEmpty);
    });

    testWidgets(
      'preserves selection across step rebuilds and handles skip and write-in',
      (tester) async {
        List<Map<String, dynamic>>? submitted;
        bool? wasCancelled;

        ChatStep makeStep(String updatedLabel) => ChatStep.fromJson(11, {
          'type': 'CORTEX_STEP_TYPE_ASK_QUESTION',
          'status': 'CORTEX_STEP_STATUS_WAITING',
          'requestedInteraction': {
            'askQuestion': {
              'questions': [
                {
                  'question': 'Pick mode',
                  'isMultiSelect': true,
                  'options': [
                    {'id': 'fast', 'text': 'Fast'},
                    {'id': 'full', 'text': updatedLabel},
                  ],
                },
              ],
            },
          },
        });

        void onSubmit(
          List<Map<String, dynamic>> responses, {
          bool cancelled = false,
        }) {
          submitted = responses;
          wasCancelled = cancelled;
        }

        await tester.pumpWidget(
          _wrapStepCard(makeStep('Full'), onSubmit: onSubmit),
        );
        await tester.tap(find.text('Fast'));
        await tester.pump();

        // Simulate trajectory stream refreshing the step at the same index.
        await tester.pumpWidget(
          _wrapStepCard(makeStep('Full (updated)'), onSubmit: onSubmit),
        );
        await tester.pump();

        await tester.enterText(find.byType(TextField), 'custom note');
        await tester.pump();
        await tester.tap(find.widgetWithText(FilledButton, 'Submit'));
        await tester.pump();

        expect(wasCancelled, isFalse);
        expect(submitted!.single['selectedOptionIds'], ['fast']);
        expect(submitted!.single['writeInResponse'], 'custom note');
        expect(submitted!.single['skipped'], isFalse);

        await tester.tap(find.widgetWithText(TextButton, 'Skip'));
        await tester.pump();
        expect(wasCancelled, isTrue);
        expect(submitted!.single['skipped'], isTrue);
      },
    );

    testWidgets('long multi-line options render without overflow at 360px', (
      tester,
    ) async {
      final step = ChatStep.fromJson(12, {
        'type': 'CORTEX_STEP_TYPE_ASK_QUESTION',
        'status': 'CORTEX_STEP_STATUS_WAITING',
        'requestedInteraction': {
          'askQuestion': {
            'questions': [
              {
                'question': 'Choose an option with very long text',
                'options': [
                  {
                    'id': 'long',
                    'text':
                        'A very long descriptive option label that must wrap cleanly across multiple lines without clipping or overflowing on narrow desktop panes',
                  },
                ],
              },
            ],
          },
        },
      });

      await tester.pumpWidget(
        _wrapStepCard(step, width: 360, onSubmit: (_, {cancelled = false}) {}),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.textContaining('must wrap cleanly'), findsOneWidget);
    });
  });

  group('Attachments paste, drop, and picker fallback', () {
    testWidgets(
      'Ctrl+V on Cyrillic layout and Shift+Insert paste clipboard images and files',
      (tester) async {
        final tempDir = Directory.systemTemp.createTempSync('repultion_paste_');
        final sampleFile = File('${tempDir.path}/note.txt')
          ..writeAsStringSync('hello');
        final backend = _ClipboardBackend();
        final controller = _TestController(backend: backend);
        addTearDown(() {
          if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
          controller.dispose();
        });

        await controller.initialize();
        await tester.pumpWidget(_wrapComposer(controller));
        await tester.pump();

        final editable = find.byType(EditableText);
        await tester.tap(editable);
        await tester.pump();
        final inputFocusNode = tester.widget<EditableText>(editable).focusNode;
        expect(inputFocusNode.hasFocus, isTrue);

        // 1. Standard Ctrl+V end-to-end pastes PNG image.
        backend.clipboard = {
          'kind': 'image',
          'mimeType': 'image/png',
          'base64Data': base64Encode([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
        };
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        try {
          await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
        } finally {
          await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        }
        await tester.pump();

        expect(controller.getDraftAttachments(null), hasLength(1));
        expect(controller.getDraftAttachments(null).single.name, endsWith('.png'));
        expect(
          controller.getDraftAttachments(null).single.mimeType,
          'image/png',
        );

        // 2. Russian layout Ctrl+М (physical keyV, Cyrillic logicalKey 'м' 0x043c)
        // dispatched directly to the composer FocusNode while Ctrl is held.
        backend.clipboard = {
          'kind': 'image',
          'mimeType': 'image/jpeg',
          'base64Data': base64Encode([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10]),
        };
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        try {
          final result = inputFocusNode.onKeyEvent?.call(
            inputFocusNode,
            const KeyDownEvent(
              physicalKey: PhysicalKeyboardKey.keyV,
              logicalKey: LogicalKeyboardKey(0x0000043c),
              timeStamp: Duration.zero,
            ),
          );
          expect(result, KeyEventResult.handled);
        } finally {
          await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        }
        await tester.pump();

        expect(controller.getDraftAttachments(null), hasLength(2));
        expect(controller.getDraftAttachments(null)[1].name, endsWith('.jpg'));
        expect(
          controller.getDraftAttachments(null)[1].mimeType,
          'image/jpeg',
        );

        // 3. Shift+Insert pastes clipboard file URI.
        backend.clipboard = {
          'kind': 'files',
          'paths': [sampleFile.uri.toString()],
        };
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        try {
          await tester.sendKeyDownEvent(LogicalKeyboardKey.insert);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.insert);
        } finally {
          await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        }
        await _waitFor(
          tester,
          () => controller.getDraftAttachments(null).length == 3,
        );

        expect(controller.getDraftAttachments(null).last.name, 'note.txt');

        // 4. Dvorak Ctrl+. (physical keyV, ASCII logicalKey period) must NOT hijack paste.
        backend.clipboard = {
          'kind': 'image',
          'mimeType': 'image/png',
          'base64Data': base64Encode([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
        };
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        try {
          final dvorakResult = inputFocusNode.onKeyEvent?.call(
            inputFocusNode,
            const KeyDownEvent(
              physicalKey: PhysicalKeyboardKey.keyV,
              logicalKey: LogicalKeyboardKey.period,
              timeStamp: Duration.zero,
            ),
          );
          expect(dvorakResult, KeyEventResult.ignored);
        } finally {
          await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        }
        await tester.pump();
        expect(controller.getDraftAttachments(null), hasLength(3));

        // 5. Shift+Insert with plain-text clipboard (kind: none) falls back to normal text paste.
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.getData') {
            return <String, dynamic>{'text': 'plain shift insert'};
          }
          if (call.method == 'Clipboard.hasStrings') {
            return <String, dynamic>{'value': true};
          }
          return null;
        });
        addTearDown(() {
          messenger.setMockMethodCallHandler(SystemChannels.platform, null);
        });
        backend.clipboard = const {'kind': 'none'};
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        try {
          final plainResult = inputFocusNode.onKeyEvent?.call(
            inputFocusNode,
            const KeyDownEvent(
              physicalKey: PhysicalKeyboardKey.insert,
              logicalKey: LogicalKeyboardKey.insert,
              timeStamp: Duration.zero,
            ),
          );
          expect(plainResult, KeyEventResult.handled);
        } finally {
          await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        }
        await tester.pump();
        await tester.pump();
        expect(
          tester.widget<EditableText>(editable).controller.text,
          'plain shift insert',
        );
        expect(controller.getDraftAttachments(null), hasLength(3));

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );

    testWidgets(
      'native drop attaches file URIs, inserts @folder mentions, and reports missing files',
      (tester) async {
        final tempDir = Directory.systemTemp.createTempSync('repultion_drop_');
        final subDir = Directory('${tempDir.path}/docs')..createSync();
        final file = File('${tempDir.path}/readme.md')
          ..writeAsStringSync('# hi');
        final missingPath = '${tempDir.path}/does_not_exist.txt';
        final backend = _ClipboardBackend();
        final controller = _TestController(backend: backend);
        addTearDown(() {
          if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
          controller.dispose();
        });

        await controller.initialize();
        await tester.pumpWidget(_wrapComposer(controller));
        await tester.pump();

        const codec = StandardMethodCodec();
        final message = codec.encodeMethodCall(
          MethodCall('onFilesDropped', [
            file.uri.toString(),
            subDir.path,
            missingPath,
          ]),
        );
        await tester.runAsync(() async {
          await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
            'agy_client/drop',
            message,
            (_) {},
          );
        });
        await _waitFor(
          tester,
          () =>
              controller.getDraftAttachments(null).isNotEmpty &&
              controller.getDraftText(null).contains('@${subDir.path}') &&
              controller.inAppNotice == 'Could not read selected file',
        );

        expect(controller.getDraftAttachments(null).single.name, 'readme.md');
        expect(controller.getDraftText(null), contains('@${subDir.path} '));
        expect(controller.inAppNotice, 'Could not read selected file');

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );

    testWidgets(
      'file picker reports oversized files and picker failures on all platforms',
      (tester) async {
        final tempDir = Directory.systemTemp.createTempSync('repultion_pick_');
        final validFile = File('${tempDir.path}/ok.txt')
          ..writeAsStringSync('ok');
        final hugeFile = File('${tempDir.path}/huge.bin');
        final raf = hugeFile.openSync(mode: FileMode.write);
        raf.truncateSync(kMaxAttachmentBytes + 1);
        raf.closeSync();

        final oldPicker = FilePickerPlatform.instance;
        final picker = _ControllableFilePicker();
        FilePickerPlatform.instance = picker;

        const channel = MethodChannel('agy_client/file_picker');
        final messenger = tester.binding.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(channel, (call) async {
          throw PlatformException(code: 'ERR', message: 'fallback failed');
        });

        final backend = _ClipboardBackend();
        final controller = _TestController(backend: backend);
        addTearDown(() {
          messenger.setMockMethodCallHandler(channel, null);
          FilePickerPlatform.instance = oldPicker;
          if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
          controller.dispose();
        });

        await controller.initialize();
        await tester.pumpWidget(_wrapComposer(controller));
        await tester.pump();

        // 1. Valid file attaches cleanly.
        picker.files = [_FakePlatformFile(validFile.uri, 'ok.txt')];
        tester
            .widget<AddContextButton>(find.byType(AddContextButton))
            .onPickFiles();
        await _waitFor(
          tester,
          () => controller.getDraftAttachments(null).isNotEmpty,
        );
        expect(controller.getDraftAttachments(null).single.name, 'ok.txt');

        // 2. Oversized file reports in-app notice.
        picker.files = [_FakePlatformFile(hugeFile.uri, 'huge.bin')];
        tester
            .widget<AddContextButton>(find.byType(AddContextButton))
            .onPickFiles();
        await _waitFor(
          tester,
          () => controller.inAppNotice == 'Attachment exceeds 15 MB limit',
        );
        expect(controller.inAppNotice, 'Attachment exceeds 15 MB limit');

        // 3. File picker failure reports user-visible notice.
        picker.shouldThrow = true;
        tester
            .widget<AddContextButton>(find.byType(AddContextButton))
            .onPickFiles();
        await _waitFor(
          tester,
          () => controller.inAppNotice == 'Could not open file picker',
        );
        expect(controller.inAppNotice, 'Could not open file picker');

        // 4. Folder picker failure reports user-visible notice.
        tester
            .widget<AddContextButton>(find.byType(AddContextButton))
            .onPickFolder!();
        await _waitFor(
          tester,
          () => controller.inAppNotice == 'Could not open folder picker',
        );
        expect(controller.inAppNotice, 'Could not open folder picker');

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );

    testWidgets(
      'file and folder pickers fall back to Linux GTK channel when portal fails',
      // testWidgets accepts only bool? skip; requires Linux GTK file picker channel.
      skip: !Platform.isLinux,
      (tester) async {
        final tempDir = Directory.systemTemp.createTempSync('repultion_lpick_');
        final validFile = File('${tempDir.path}/ok.txt')
          ..writeAsStringSync('ok');
        final pickedDir = Directory('${tempDir.path}/ctx')..createSync();
        final hugeFile = File('${tempDir.path}/huge.bin');
        final raf = hugeFile.openSync(mode: FileMode.write);
        raf.truncateSync(kMaxAttachmentBytes + 1);
        raf.closeSync();

        final oldPicker = FilePickerPlatform.instance;
        FilePickerPlatform.instance = _ThrowingFilePicker();

        const channel = MethodChannel('agy_client/file_picker');
        final messenger = tester.binding.defaultBinaryMessenger;
        var shouldThrowFallback = false;
        var fallbackPaths = <String>[validFile.path];
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'pickFiles') {
            if (shouldThrowFallback) {
              throw PlatformException(code: 'ERR', message: 'gtk failed');
            }
            return fallbackPaths;
          }
          if (call.method == 'pickDirectory') {
            if (shouldThrowFallback) {
              throw PlatformException(code: 'ERR', message: 'gtk failed');
            }
            return pickedDir.path;
          }
          return null;
        });

        final backend = _ClipboardBackend();
        final controller = _TestController(backend: backend);
        addTearDown(() {
          messenger.setMockMethodCallHandler(channel, null);
          FilePickerPlatform.instance = oldPicker;
          if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
          controller.dispose();
        });

        await controller.initialize();
        await tester.pumpWidget(_wrapComposer(controller));
        await tester.pump();

        // 1. Primary picker throws -> Linux fallback succeeds.
        tester
            .widget<AddContextButton>(find.byType(AddContextButton))
            .onPickFiles();
        await _waitFor(
          tester,
          () => controller.getDraftAttachments(null).isNotEmpty,
        );
        expect(controller.getDraftAttachments(null).single.name, 'ok.txt');

        // 1b. Primary folder picker throws -> Linux fallback adds @folder mention.
        tester
            .widget<AddContextButton>(find.byType(AddContextButton))
            .onPickFolder!();
        await _waitFor(
          tester,
          () => controller.getDraftText(null).contains('@${pickedDir.path}'),
        );
        expect(controller.getDraftText(null), contains('@${pickedDir.path} '));

        // 2. Oversized file reports in-app notice.
        fallbackPaths = [hugeFile.path];
        tester
            .widget<AddContextButton>(find.byType(AddContextButton))
            .onPickFiles();
        await _waitFor(
          tester,
          () => controller.inAppNotice == 'Attachment exceeds 15 MB limit',
        );
        expect(controller.inAppNotice, 'Attachment exceeds 15 MB limit');

        // 3. Both pickers fail -> user-visible notice.
        shouldThrowFallback = true;
        tester
            .widget<AddContextButton>(find.byType(AddContextButton))
            .onPickFiles();
        await _waitFor(
          tester,
          () => controller.inAppNotice == 'Could not open file picker',
        );
        expect(controller.inAppNotice, 'Could not open file picker');

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );
  });
}
