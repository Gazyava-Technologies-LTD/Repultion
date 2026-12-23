import 'dart:async';

import 'package:agy_client/core/agy_controller.dart';
import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/pages/chat_page.dart';
import 'package:agy_client/ui/pages/inspector_panel.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:agy_client/ui/widgets/chat_step_card.dart';
import 'package:agy_client/ui/widgets/chat_timeline_view.dart';
import 'package:agy_client/ui/widgets/split_chat_pane.dart';
import 'package:agy_client/ui/widgets/work_steps_group.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/layout_fixtures.dart';
import '../helpers/test_controller.dart';

final _rail = find.byKey(const ValueKey('chat_timeline_scrollbar'));
final _timeline = find.byType(ChatTimelineView);

TimelineScrollbarPainter _painter(WidgetTester tester) =>
    tester.widget<CustomPaint>(_rail).painter! as TimelineScrollbarPainter;

ChatTimelineView _view(WidgetTester tester) =>
    tester.widget<ChatTimelineView>(_timeline);

void main() {
  testWidgets(
    'the chat thumb keeps its grab point across heterogeneous history',
    (tester) async {
      final controller = _LongChatController()..showConversation();
      addTearDown(controller.dispose);
      await _mount(tester, _chatPage(controller));
      await tester.pumpAndSettle();

      final view = _view(tester);
      final position = view.scrollController.position;
      expect(view.entryIds.length, greaterThanOrEqualTo(240));
      expect(find.byType(ChatStepCard).evaluate().length, lessThan(40));
      expect(position.pixels, 0);
      _expectContrast(tester);

      final initial = _painter(tester).metrics;
      expect(initial.thumbRect.height, greaterThanOrEqualTo(32));
      final grabOffset = initial.thumbRect.height / 4;
      final origin = tester.getTopLeft(_rail);
      final x = initial.thumbRect.center.dx;
      final start = initial.thumbRect.top + grabOffset;
      final end = initial.trackRect.top + grabOffset;
      final mouse = await tester.startGesture(
        origin + Offset(x, start),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      expect(_painter(tester).metrics.isDragging, isTrue);

      Future<void> move(double y) async {
        await mouse.moveTo(origin + Offset(x, y));
        await tester.pump();
        final metrics = _painter(tester).metrics;
        expect(
          metrics.thumbRect.height,
          closeTo(initial.thumbRect.height, 1e-8),
        );
        expect(metrics.dragOffset, closeTo(grabOffset, 1e-8));
        final cursorError = (metrics.thumbRect.top + grabOffset - y).abs();
        expect(cursorError, lessThanOrEqualTo(1));
        expect(metrics.isDragging, isTrue);
      }

      var testedLiveUpdates = false;
      var previousPixels = position.pixels;
      for (var index = 1; index <= 40; index++) {
        await move(start + (end - start) * index / 40);
        expect(position.pixels, greaterThanOrEqualTo(previousPixels));
        previousPixels = position.pixels;

        final groupHeader = find
            .descendant(
              of: find.byType(WorkStepsGroupCard),
              matching: find.byType(InkWell),
            )
            .hitTestable();
        if (!testedLiveUpdates &&
            index >= 5 &&
            index <= 35 &&
            groupHeader.evaluate().isNotEmpty) {
          final frozen = _painter(tester).metrics.thumbRect;
          final group = find
              .ancestor(
                of: groupHeader.first,
                matching: find.byType(WorkStepsGroupCard),
              )
              .first;
          final collapsedHeight = tester.getSize(group).height;
          controller.streamLatestTokens();
          await tester.tap(groupHeader.first, pointer: 50);
          final center = tester.getCenter(_timeline);
          tester.binding.handlePointerEvent(
            PointerScrollEvent(
              position: center,
              scrollDelta: const Offset(0, 180),
            ),
          );
          tester.binding.handlePointerEvent(
            PointerScrollInertiaCancelEvent(position: center),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          expect(tester.getSize(group).height, greaterThan(collapsedHeight));
          expect(_painter(tester).metrics.thumbRect, frozen);
          expect(_painter(tester).metrics.isDragging, isTrue);
          expect(position.pixels, previousPixels);
          testedLiveUpdates = true;
        }
      }
      expect(testedLiveUpdates, isTrue);
      await tester.pumpAndSettle();
      expect(position.pixels, position.maxScrollExtent);
      expect(find.text('Message 0').hitTestable(), findsOneWidget);

      previousPixels = position.pixels;
      for (var index = 1; index <= 40; index++) {
        await move(end + (start - end) * index / 40);
        expect(position.pixels, lessThanOrEqualTo(previousPixels));
        previousPixels = position.pixels;
      }
      expect(position.pixels, 0);
      await mouse.up();
      await tester.pumpAndSettle();
      expect(_painter(tester).metrics.isDragging, isFalse);
      expect(position.pixels, 0);

      tester.binding.handlePointerEvent(
        PointerScrollEvent(
          position: tester.getCenter(_timeline),
          scrollDelta: const Offset(0, -180),
        ),
      );
      await tester.pumpAndSettle();
      expect(position.pixels, greaterThan(0));

      final thumb = _painter(tester).metrics.thumbRect;
      final quickDrag = await tester.startGesture(
        origin + thumb.center,
        kind: PointerDeviceKind.mouse,
      );
      await quickDrag.moveTo(origin + Offset(x, initial.trackRect.top));
      await quickDrag.up();
      await tester.pumpAndSettle();
      expect(position.pixels, position.maxScrollExtent);
      expect(find.text('Message 0').hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('a delayed send respects a later drag and an A → B → A switch', (
    tester,
  ) async {
    final controller = _LongChatController()..showConversation();
    addTearDown(controller.dispose);
    await _mount(tester, _chatPage(controller));
    await tester.pumpAndSettle();
    final scroll = _view(tester).scrollController;

    Future<Completer<void>> send() async {
      await tester.enterText(find.byType(TextField), 'Send while reading');
      await tester.pumpAndSettle();
      final sendButton = find.descendant(
        of: find.byKey(const ValueKey('btn_send')),
        matching: find.byType(FilledButton),
      );
      expect(tester.widget<FilledButton>(sendButton).onPressed, isNotNull);
      await tester.tap(sendButton);
      await tester.pump();
      return controller.pendingSend!;
    }

    final first = await send();
    final thumb = _painter(tester).metrics.thumbRect;
    final mouse = await tester.startGesture(
      tester.getTopLeft(_rail) + thumb.center,
      kind: PointerDeviceKind.mouse,
    );
    await mouse.moveBy(const Offset(0, -80));
    await tester.pump();
    await mouse.up();
    await tester.pumpAndSettle();
    final draggedOffset = scroll.offset;
    expect(draggedOffset, greaterThan(0));
    first.complete();
    await tester.pumpAndSettle();
    expect(scroll.offset, draggedOffset);

    final second = await send();
    expect(second, isNot(same(first)));
    controller.switchConversation('other');
    controller.switchConversation('main');
    await tester.pumpAndSettle();
    expect(scroll.offset, 0);
    scroll.jumpTo(450);
    await tester.pumpAndSettle();
    second.complete();
    await tester.pumpAndSettle();
    expect(scroll.offset, 450);
  });

  testWidgets(
    'split history resets at the newest entry and routes Allow and Deny',
    (tester) async {
      final controller = _SplitController();
      addTearDown(controller.dispose);
      await controller.initialize();
      await controller.selectConversation('main');
      await controller.openSplitConversation('side-a', isSideQuestion: true);
      await _mount(
        tester,
        SplitChatPane(controller: controller, onOpenFile: (_) {}),
        brightness: Brightness.dark,
      );
      await tester.pumpAndSettle();

      final scroll = _view(tester).scrollController;
      expect(scroll.offset, 0);
      expect(find.text('side-a newest').hitTestable(), findsOneWidget);
      _expectContrast(tester);
      scroll.jumpTo(500);
      await tester.pump();
      final thumb = _painter(tester).metrics.thumbRect;
      final mouse = await tester.startGesture(
        tester.getTopLeft(_rail) + thumb.center,
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      expect(scroll.isThumbDragActive, isTrue);

      await controller.openSplitConversation('side-b', isSideQuestion: true);
      await tester.pump();
      expect(scroll.offset, 0);
      expect(scroll.isThumbDragActive, isFalse);
      expect(find.text('side-b newest').hitTestable(), findsOneWidget);
      await mouse.up();
      await tester.tap(find.text('Allow'));
      await tester.pump();
      expect(find.text('Response sent…'), findsOneWidget);
      await tester.tap(find.text('Deny'));
      await tester.pump();
      expect(controller.interactions, hasLength(1));

      controller.advanceSideBToDenyStep();
      await controller.openSplitConversation('side-b', isSideQuestion: true);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Deny'));
      await tester.pump();

      expect(controller.activeCascadeId, 'main');
      expect(controller.splitCascadeId, 'side-b');
      expect(controller.interactions, [
        {
          'cascadeId': 'side-b',
          'interaction': {
            'trajectoryId': 'side-b',
            'stepIndex': 250,
            'runCommand': {'confirm': true},
          },
        },
        {
          'cascadeId': 'side-b',
          'interaction': {
            'trajectoryId': 'side-b',
            'stepIndex': 251,
            'runCommand': {'confirm': false},
          },
        },
      ]);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      controller.dispose();
    },
  );
}

ChatPage _chatPage(AgyController controller) => ChatPage(
  controller: controller,
  sidebarCollapsed: false,
  onToggleSidebar: () {},
  inspectorOpen: false,
  inspectorTab: InspectorTab.files,
  onOpenInspectorTab: (_) {},
);

Future<void> _mount(
  WidgetTester tester,
  Widget body, {
  Brightness brightness = Brightness.light,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(920, 620);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetPhysicalSize);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAgyTheme(
        brightness: brightness,
        seedColor: const Color(kAgyDefaultSeedArgb),
      ),
      home: Scaffold(body: body),
    ),
  );
}

void _expectContrast(WidgetTester tester) {
  final surface = Theme.of(tester.element(_rail)).colorScheme.surface
      .computeLuminance();
  final thumb = _painter(tester).color.computeLuminance();
  final lighter = surface > thumb ? surface : thumb;
  final darker = surface > thumb ? thumb : surface;
  expect((lighter + 0.05) / (darker + 0.05), greaterThanOrEqualTo(3));
}

class _LongChatController extends LayoutSweepController {
  @override
  String activeCascadeId = 'main';

  @override
  ServerStatus get serverStatus => const ServerStatus(state: 'running', port: 7671);

  Completer<void>? pendingSend;

  @override
  Future<void> sendMessage(
    String text, {
    List<PendingAttachment> attachments = const [],
    bool forceImmediate = false,
  }) => (pendingSend = Completer<void>()).future;

  void switchConversation(String id) {
    activeCascadeId = id;
    notifyListeners();
  }

  List<ChatStep> _steps = List.generate(260, (index) {
    if (index >= 60 && index < 220 && index % 4 == 0) {
      return ChatStep(
        index: index,
        kind: ChatStepKind.mcpTool,
        rawType: 'MCP_TOOL',
        status: 'DONE',
        title: 'Inspect workspace $index',
        codeOrOutput: '{"result": "checked"}',
      );
    }
    final text = index >= 65 && index < 145
        ? 'Message $index\n\n```dart\n${List.filled(22, 'final result = calculate();').join('\n')}\n```'
        : 'Message $index';
    return _message(index, text, withImage: index >= 145 && index < 186);
  });

  @override
  List<ChatStep> get activeSteps => _steps;

  void streamLatestTokens() {
    final last = _steps.last;
    _steps = [
      ..._steps.take(_steps.length - 1),
      _message(
        last.index,
        '${last.text} ${List.filled(80, 'streamed').join(' ')}',
      ),
    ];
    notifyListeners();
  }
}

ChatStep _message(int index, String text, {bool withImage = false}) => ChatStep(
  index: index,
  kind: ChatStepKind.plannerResponse,
  rawType: 'PLANNER_RESPONSE',
  status: 'DONE',
  text: text,
  mediaBase64: withImage
      ? const [
          PendingAttachment(
            name: 'preview.png',
            mimeType: 'image/png',
            base64Data: 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYPj/HwADAgH/5ncLrgAAAABJRU5ErkJggg==',
          ),
        ]
      : const [],
);

class _SplitController extends HermeticTestController {
  _SplitController()
    : super(
        backend: FakeNativeBackend(nativeLoaded: false, serverState: 'running'),
      );

  final interactions = <Map<String, dynamic>>[];
  bool _sideBAdvanced = false;

  void advanceSideBToDenyStep() {
    _sideBAdvanced = true;
  }

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async {
    final id = body['cascadeId'];
    if (method == 'HandleCascadeUserInteraction') interactions.add(body);
    if (method != 'GetCascadeTrajectorySteps') return {};
    return {
      'steps': [
        for (var index = 0; index < 250; index++)
          {
            'type': 'CORTEX_STEP_TYPE_PLANNER_RESPONSE',
            'status': 'CORTEX_STEP_STATUS_DONE',
            'plannerResponse': {
              'response': index == 249 ? '$id newest' : '$id message $index',
            },
          },
        if (id == 'side-b' && _sideBAdvanced)
          {
            'type': 'CORTEX_STEP_TYPE_RUN_COMMAND',
            'status': 'CORTEX_STEP_STATUS_DONE',
            'runCommand': {'commandLine': 'dart --version'},
          },
        if (id == 'side-b')
          {
            'type': 'CORTEX_STEP_TYPE_RUN_COMMAND',
            'status': 'CORTEX_STEP_STATUS_WAITING',
            'runCommand': {'commandLine': 'dart --version'},
            'requestedInteraction': {'runCommand': <String, dynamic>{}},
          },
      ],
    };
  }
}
