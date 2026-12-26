import 'dart:async';
import 'dart:ui' show PointerDeviceKind;

import 'package:agy_client/core/models.dart';
import 'package:agy_client/ui/app_shell.dart';
import 'package:agy_client/ui/pages/chat_page.dart';
import 'package:agy_client/ui/pages/settings/controls.dart';
import 'package:agy_client/ui/pages/settings/navigation.dart';
import 'package:agy_client/ui/pages/settings_page.dart';
import 'package:agy_client/ui/theme.dart';
import 'package:flutter/gestures.dart' show kSecondaryMouseButton;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/fake_backend.dart';
import '../helpers/test_controller.dart';

const _projectA = ProjectItem(id: 'project-a', name: 'Project A');
const _projectB = ProjectItem(id: 'project-b', name: 'Project B');
const _profile = AccountProfile(
  id: 'secondary',
  appDataDir: 'test-secondary',
  label: 'Secondary profile',
  email: 'secondary@example.test',
  isolated: true,
);
const _modelId = 'installed-test-model';
const _otherModelId = 'other-test-model';

class _Backend extends FakeNativeBackend {
  _Backend()
    : super(
        nativeLoaded: false,
        serverState: 'running',
        supportsEventWakeup: true,
        supportsVoiceInput: true,
        initialSettings: const ClientSettings(
          autoStartServer: false,
          accounts: [_profile],
          voiceModelId: _modelId,
        ),
        initialVoiceStatus: const VoiceStatus(
          runtimeInstalled: true,
          activeModelId: _modelId,
          activeModelInstalled: true,
          models: [
            VoiceModelInfo(
              id: _modelId,
              displayName: 'Installed test model',
              description: '',
              kind: 'test',
              sizeBytes: 0,
              installed: true,
              isDefault: true,
            ),
            VoiceModelInfo(
              id: _otherModelId,
              displayName: 'Other test model',
              description: '',
              kind: 'test',
              sizeBytes: 0,
              installed: true,
              isDefault: false,
            ),
          ],
        ),
      );

  final requests = <({String id, String method, Map<String, dynamic> body})>[];

  List<({String id, String method, Map<String, dynamic> body})> calls(
    String method,
  ) => requests.where((request) => request.method == method).toList();

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    requests.add((id: requestId, method: method, body: body));
    if (method != 'DeleteProject') complete(requestId);
  }

  void complete(String requestId) => enqueueEvent(
    CoreEvent(
      type: 'rpcResult',
      raw: {
        'type': 'rpcResult',
        'requestId': requestId,
        'ok': true,
        'data': <String, dynamic>{},
      },
    ),
  );
}

class _Controller extends HermeticTestController {
  _Controller(_Backend backend) : super(backend: backend);

  List<ConversationSummary> sidebarConversations = const [];
  List<ProjectItem> sidebarProjects = const [];
  final profileRemovals = <String>[];
  final modelDeletions = <String>[];
  final profileResponse = Completer<void>();
  final modelResponse = Completer<void>();
  String? bannerError;
  String? notice;
  String installStage = '';

  @override
  List<ConversationSummary> get conversations => sidebarConversations;

  @override
  List<ProjectItem> get projects => sidebarProjects;

  @override
  List<ProjectItem> get visibleProjects => sidebarProjects;

  @override
  String? get lastError => bannerError ?? super.lastError;

  @override
  void clearError() {
    bannerError = null;
    super.clearError();
    notifyListeners();
  }

  @override
  String? get inAppNotice => notice;

  @override
  String get backendInstallStage => installStage;

  @override
  bool get applyingBackendUpdate => installStage.isNotEmpty;

  @override
  double? get backendInstallProgress => 0.5;

  @override
  Future<void> checkBackendUpdates({bool silent = false}) async {}

  @override
  Future<void> loadGeminiUserSettings() async {}

  @override
  Future<void> refreshWslDistros() async {}

  @override
  Future<void> removeAccount(String accountId) async {
    profileRemovals.add(accountId);
    await profileResponse.future;
    await super.removeAccount(accountId);
  }

  @override
  Future<bool> deleteLocalVoiceModel(String modelId) async {
    modelDeletions.add(modelId);
    await modelResponse.future;
    return super.deleteLocalVoiceModel(modelId);
  }
}

Future<void> _open(
  WidgetTester tester,
  HermeticTestController ctrl, {
  Size size = const Size(1100, 900),
  bool settings = false,
  bool account = false,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(ctrl.dispose);
  await ctrl.initialize();
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAgyTheme(
        brightness: Brightness.light,
        seedColor: const Color(kAgyDefaultSeedArgb),
      ),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(disableAnimations: true),
        child: child!,
      ),
      home: settings
          ? Scaffold(
              body: SettingsPage(
                controller: ctrl,
                onBackToChat: () {},
                initialOpenAccount: account,
              ),
            )
          : AgyAppShell(controller: ctrl),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _rightClick(WidgetTester tester, Finder target) async {
  await tester.tap(
    target,
    kind: PointerDeviceKind.mouse,
    buttons: kSecondaryMouseButton,
  );
  await tester.pumpAndSettle();
}

Finder _dialogText(String text) =>
    find.descendant(of: find.byType(AlertDialog), matching: find.text(text));

Future<void> _openProject(WidgetTester tester, ProjectItem project) async {
  final nav = find.byType(SettingsNavigation);
  final target = find.descendant(of: nav, matching: find.text(project.name));
  await tester.ensureVisible(target);
  await tester.tap(target);
  await tester.pumpAndSettle();
}

const _a = ConversationSummary(
  cascadeId: 'A',
  trajectoryId: '',
  title: 'Title A',
);
const _b = ConversationSummary(
  cascadeId: 'B',
  trajectoryId: '',
  title: 'Title B',
);
const _c = ConversationSummary(
  cascadeId: 'C',
  trajectoryId: '',
  title: 'Title C',
);
final _longMessage = List.filled(
  70,
  'A long language server message with details.\n',
).join();

class _ProjectBackend extends _Backend {
  bool localProjectExists = true;
  bool duplicateProjectRows = false;
  final conversationRenameTargets = <String>[];
  bool holdRemoteList = false;
  final remoteLists = <String>[];
  final routedDeletes = <String>[];
  final conversationDeleteTargets = <String>[];

  @override
  void rpcAsync(
    String requestId,
    String service,
    String method,
    Map<String, dynamic> body,
  ) {
    final remote = service.startsWith('remote/');
    if (method == 'DeleteProject') routedDeletes.add(service);
    if (method == 'UpdateConversationAnnotations') {
      conversationRenameTargets.add(service);
    }
    if (method == 'DeleteCascadeTrajectory') {
      conversationDeleteTargets.add(service);
    }
    if (method == 'GetAllCascadeTrajectories') {
      result(
        requestId,
        data: {
          'trajectorySummaries': {
            'B': {'summary': remote ? 'Remote chat' : 'Local chat'},
            if (duplicateProjectRows) ...{
              'A': {'summary': 'Second project chat'},
              'C': {'summary': 'Chat from repeated row'},
            },
          },
        },
      );
      return;
    }
    if (method == 'ListProjects' && body.isEmpty) {
      if (remote && holdRemoteList) {
        remoteLists.add(requestId);
        return;
      }
      result(
        requestId,
        data: {
          'projectIds': [
            if (remote || localProjectExists) _projectA.id,
            if (duplicateProjectRows) _projectB.id,
          ],
        },
      );
      return;
    }
    if (method == 'ReadProjects') {
      result(
        requestId,
        data: {
          'projects': [
            {
              'id': _projectA.id,
              'name': remote ? 'Remote project' : _projectA.name,
              if (duplicateProjectRows)
                'projectConversations': {
                  'conversations': [
                    {'conversationId': 'B'},
                  ],
                },
            },
            if (duplicateProjectRows) ...[
              {
                'id': _projectB.id,
                'name': _projectB.name,
                'projectConversations': {
                  'conversations': [
                    {'conversationId': 'A'},
                  ],
                },
              },
              {
                'id': _projectA.id,
                'name': 'Duplicate project row',
                'projectConversations': {
                  'conversations': [
                    {'conversationId': 'C'},
                  ],
                },
              },
            ],
          ],
        },
      );
      return;
    }
    super.rpcAsync(requestId, service, method, body);
  }

  void result(
    String id, {
    Map<String, dynamic> data = const {},
    String? error,
  }) {
    enqueueEvent(
      CoreEvent(
        type: 'rpcResult',
        raw: {
          'type': 'rpcResult',
          'requestId': id,
          'ok': error == null,
          'data': data,
          'error': error,
        },
      ),
    );
  }
}

class _RealProjectsController extends HermeticTestController {
  _RealProjectsController(_ProjectBackend backend) : super(backend: backend);

  @override
  Future<void> checkBackendUpdates({bool silent = false}) async {}
  @override
  Future<void> loadGeminiUserSettings() async {}
  @override
  Future<void> refreshWslDistros() async {}
}

void main() {
  testWidgets('A3: header Rename cannot rename a replacement SSH chat', (
    tester,
  ) async {
    final backend = _ProjectBackend();
    final ctrl = _RealProjectsController(backend);
    await _open(tester, ctrl);
    await ctrl.refreshConversations();
    await ctrl.selectConversation('B');
    await tester.pumpAndSettle();
    final title = find.descendant(
      of: find.byType(ChatPage),
      matching: find.text('Local chat'),
    );
    expect(title, findsOneWidget);
    await tester.tap(title);
    await tester.pumpAndSettle();
    expect(_dialogText('Rename Conversation'), findsOneWidget);

    await ctrl.selectRemoteHost('test-ssh-target');
    await ctrl.selectConversation('B');
    await tester.pumpAndSettle();
    expect(ctrl.activeConversationSummary?.title, 'Remote chat');
    await tester.enterText(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      ),
      'New name for the local chat',
    );
    await tester.tap(_dialogText('Save'));
    await tester.pumpAndSettle();
    expect(backend.conversationRenameTargets, isEmpty);
  });

  testWidgets(
    'A3: header Rename and Delete work in the same context after cancellations',
    (tester) async {
      final backend = _ProjectBackend();
      final ctrl = _RealProjectsController(backend);
      await _open(tester, ctrl);
      await ctrl.refreshConversations();
      await ctrl.selectConversation('B');
      await tester.pumpAndSettle();
      final title = find.descendant(
        of: find.byType(ChatPage),
        matching: find.text('Local chat'),
      );
      await tester.tap(title);
      await tester.pumpAndSettle();
      await tester.tap(_dialogText('Cancel'));
      await tester.pumpAndSettle();
      expect(backend.conversationRenameTargets, isEmpty);
      await tester.tap(title);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.byType(TextField),
        ),
        'New name for the local chat',
      );
      await tester.tap(_dialogText('Save'));
      await tester.pumpAndSettle();
      expect(
        backend.conversationRenameTargets.single,
        isNot(startsWith('remote/')),
      );
      expect(backend.calls('UpdateConversationAnnotations').single.body, {
        'cascadeId': 'B',
        'mergeAnnotations': true,
        'annotations': {'title': 'New name for the local chat'},
      });

      final menu = find.descendant(
        of: find.byType(ChatPage),
        matching: find.byTooltip('Conversation actions'),
      );
      await tester.tap(menu);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(backend.conversationDeleteTargets, isEmpty);
      await tester.tap(menu);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete conversation'));
      await tester.pumpAndSettle();
      await tester.tap(_dialogText('Delete'));
      await tester.pumpAndSettle();
      expect(
        backend.conversationDeleteTargets.single,
        isNot(startsWith('remote/')),
      );
    },
  );

  testWidgets(
    'A3: repeated ReadProjects IDs keep the first project and every chat available',
    (tester) async {
      final backend = _ProjectBackend()..duplicateProjectRows = true;
      final ctrl = _RealProjectsController(backend);
      await _open(tester, ctrl);
      await ctrl.refreshConversations();
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(ctrl.visibleProjects.map((p) => p.id), [
        _projectA.id,
        _projectB.id,
      ]);
      expect(ctrl.visibleProjects.first.name, _projectA.name);
      expect(
        ctrl.visibleProjects.first.conversationIds,
        unorderedEquals(['B', 'C']),
      );
      expect(find.text(_projectA.name), findsOneWidget);
      expect(find.text(_projectB.name), findsOneWidget);
      expect(find.text('Duplicate project row'), findsNothing);
      expect(find.text('Local chat'), findsOneWidget);
      expect(find.text('Second project chat'), findsOneWidget);
      final extraChat = find.text('Chat from repeated row');
      expect(extraChat.hitTestable(), findsOneWidget);
      final firstRowY = tester.getTopLeft(find.text(_projectA.name)).dy;
      final secondRowY = tester.getTopLeft(find.text(_projectB.name)).dy;
      expect(firstRowY, lessThan(secondRowY));

      await ctrl.refreshConversations();
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(find.text(_projectA.name)).dy, firstRowY);
      expect(tester.getTopLeft(find.text(_projectB.name)).dy, secondRowY);
      await _rightClick(tester, extraChat);
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      expect(ctrl.activeCascadeId, 'C');
    },
  );

  testWidgets(
    'A2: a sidebar chat delete cannot target the replacement SSH host',
    (tester) async {
      final backend = _ProjectBackend();
      final ctrl = _RealProjectsController(backend);
      await _open(tester, ctrl);
      await ctrl.refreshConversations();
      await tester.pumpAndSettle();
      expect(ctrl.conversations.single.title, 'Local chat');
      await _rightClick(tester, find.text('Local chat'));
      await tester.tap(find.text('Delete'));
      await tester.pumpAndSettle();
      expect(_dialogText('Local chat'), findsOneWidget);
      await ctrl.selectRemoteHost('test-ssh-target');
      await tester.pumpAndSettle();
      expect(ctrl.conversations.single.title, 'Remote chat');
      await tester.tap(_dialogText('Delete'));
      await tester.pumpAndSettle();
      expect(backend.conversationDeleteTargets, isEmpty);
    },
  );

  testWidgets('A2: delete RPC failure should leave the selected project open', (
    tester,
  ) async {
    final backend = _ProjectBackend();
    final ctrl = _RealProjectsController(backend);
    await _open(tester, ctrl, settings: true);
    await ctrl.refreshConversations();
    await tester.pumpAndSettle();
    await _openProject(tester, _projectA);
    await tester.tap(find.text('Delete Project'));
    await tester.pumpAndSettle();
    await tester.tap(_dialogText('Delete'));
    await tester.pump();
    backend.result(
      backend.calls('DeleteProject').single.id,
      error: 'Test permission denied',
    );
    await tester.pumpAndSettle();
    expect(ctrl.lastError, contains('Test permission denied'));
    expect(find.text('Delete Project'), findsOneWidget);
    expect(ctrl.visibleProjects.single.id, _projectA.id);

    await tester.tap(find.text('Delete Project'));
    await tester.pumpAndSettle();
    await tester.tap(_dialogText('Delete'));
    await tester.pump();
    expect(backend.calls('DeleteProject'), hasLength(2));
    backend.localProjectExists = false;
    backend.complete(backend.calls('DeleteProject').last.id);
    await tester.pumpAndSettle();

    expect(ctrl.visibleProjects, isEmpty);
    expect(
      tester
          .widget<SettingsNavigation>(find.byType(SettingsNavigation))
          .activePage,
      SettingsPageId.general,
    );
  });

  testWidgets(
    'A2: a completed deletion leaves projects on the replacement SSH host intact',
    (tester) async {
      final backend = _ProjectBackend();
      final ctrl = _RealProjectsController(backend);
      await _open(tester, ctrl, settings: true);
      await ctrl.refreshConversations();
      await tester.pumpAndSettle();
      await _openProject(tester, _projectA);
      await tester.tap(find.text('Delete Project'));
      await tester.pumpAndSettle();
      await tester.tap(_dialogText('Delete'));
      await tester.pump();
      await ctrl.selectRemoteHost('test-ssh-target');
      await tester.pumpAndSettle();
      expect(ctrl.visibleProjects.single.name, 'Remote project');
      expect(backend.routedDeletes.single, isNot(startsWith('remote/')));
      ctrl.startNewConversationInProject(ctrl.visibleProjects.single);
      expect(ctrl.draftProject?.name, 'Remote project');
      backend.holdRemoteList = true;
      backend.complete(backend.calls('DeleteProject').single.id);
      await tester.pumpAndSettle();
      expect(ctrl.visibleProjects.map((p) => p.name), ['Remote project']);
      expect(backend.remoteLists, isEmpty);
      expect(ctrl.draftProject?.name, 'Remote project');
    },
  );

  testWidgets('A2: Escape during install keeps the hidden error', (
    tester,
  ) async {
    final ctrl = _Controller(_Backend())
      ..bannerError = 'Previous error'
      ..installStage = 'Installing test backend';
    await _open(tester, ctrl);
    expect(find.text('Installing test backend'), findsOneWidget);
    expect(find.text('Previous error'), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(ctrl.lastError, 'Previous error');
    ctrl.installStage = '';
    ctrl.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.text('Previous error'), findsOneWidget);
  });

  testWidgets('A2: project menu action is ignored for a replacement SSH host', (
    tester,
  ) async {
    final backend = _ProjectBackend();
    final ctrl = _RealProjectsController(backend);
    await _open(tester, ctrl);
    await ctrl.refreshConversations();
    await tester.pumpAndSettle();
    await _rightClick(tester, find.text(_projectA.name));
    await ctrl.selectRemoteHost('test-ssh-target');
    await tester.pumpAndSettle();
    expect(ctrl.visibleProjects.single.name, 'Remote project');
    expect(find.text('New Conversation in Project'), findsOneWidget);
    await tester.tap(find.text('New Conversation in Project'));
    await tester.pumpAndSettle();
    expect(ctrl.draftProject?.name, isNull);
  });

  testWidgets('A2: repeated project conversation IDs render a usable sidebar', (
    tester,
  ) async {
    final ctrl = _Controller(_Backend())
      ..sidebarConversations = [_b, _a]
      ..sidebarProjects = [
        ProjectItem.fromJson({
          'id': 'group',
          'name': 'Project group',
          'projectConversations': {
            'conversations': [
              {'conversationId': 'B'},
              {'conversationId': 'A'},
              {'conversationId': 'B'},
            ],
          },
        }),
      ];
    await _open(tester, ctrl);
    expect(tester.takeException(), isNull);
    expect(find.text(_b.title), findsOneWidget);
    expect(find.text(_a.title), findsOneWidget);
    expect(
      tester.getTopLeft(find.text(_b.title)).dy,
      lessThan(tester.getTopLeft(find.text(_a.title)).dy),
    );
  });

  testWidgets('A2: chat menu ignores selection after switching SSH', (
    tester,
  ) async {
    final backend = _ProjectBackend();
    final ctrl = _RealProjectsController(backend);
    await _open(tester, ctrl);
    await ctrl.refreshConversations();
    await tester.pumpAndSettle();
    await _rightClick(tester, find.text('Local chat'));
    await ctrl.selectRemoteHost('test-ssh-target');
    await tester.pumpAndSettle();
    expect(ctrl.conversations.single.cascadeId, 'B');
    expect(ctrl.conversations.single.title, 'Remote chat');

    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsNothing);
    expect(backend.conversationDeleteTargets, isEmpty);
  });

  testWidgets(
    'A2: delete project ignores a late RPC error after an SSH round trip',
    (tester) async {
      final backend = _ProjectBackend();
      final ctrl = _RealProjectsController(backend);
      await _open(tester, ctrl, settings: true);
      await ctrl.refreshConversations();
      await tester.pumpAndSettle();
      await _openProject(tester, _projectA);
      await tester.tap(find.text('Delete Project'));
      await tester.pumpAndSettle();
      await tester.tap(_dialogText('Delete'));
      await tester.pump();

      await ctrl.selectRemoteHost('test-ssh-target');
      await ctrl.selectRemoteHost(null);
      await tester.pumpAndSettle();
      expect(ctrl.activeRemoteId, isNull);
      expect(ctrl.visibleProjects.single.name, _projectA.name);

      backend.result(
        backend.calls('DeleteProject').single.id,
        error: 'Old deletion failure',
      );
      await tester.pumpAndSettle();
      expect(ctrl.lastError, isNull);
      expect(find.text('Delete Project'), findsOneWidget);
    },
  );

  testWidgets(
    'A2: delete project rejects confirmation after an SSH round trip',
    (tester) async {
      final backend = _ProjectBackend();
      final ctrl = _RealProjectsController(backend);
      await _open(tester, ctrl, settings: true);
      await ctrl.refreshConversations();
      await tester.pumpAndSettle();
      await _openProject(tester, _projectA);
      await tester.tap(find.text('Delete Project'));
      await tester.pumpAndSettle();

      await ctrl.selectRemoteHost('test-ssh-target');
      await ctrl.selectRemoteHost(null);
      await tester.pumpAndSettle();
      expect(ctrl.activeRemoteId, isNull);
      expect(ctrl.visibleProjects.single.name, _projectA.name);

      await tester.tap(_dialogText('Delete'));
      await tester.pumpAndSettle();
      expect(backend.calls('DeleteProject'), isEmpty);
      expect(find.text('Delete Project'), findsOneWidget);
    },
  );

  testWidgets('A2: chat header confirmation ignores replacement SSH chat', (
    tester,
  ) async {
    final backend = _ProjectBackend();
    final ctrl = _RealProjectsController(backend);
    await _open(tester, ctrl);
    await ctrl.refreshConversations();
    await ctrl.selectConversation('B');
    await tester.pumpAndSettle();
    final menu = find.descendant(
      of: find.byType(ChatPage),
      matching: find.byTooltip('Conversation actions'),
    );
    await tester.tap(menu);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete conversation'));
    await tester.pumpAndSettle();
    expect(_dialogText('Local chat'), findsOneWidget);

    await ctrl.selectRemoteHost('test-ssh-target');
    await ctrl.selectConversation('B');
    await tester.pumpAndSettle();
    expect(ctrl.activeConversationSummary?.title, 'Remote chat');

    await tester.tap(_dialogText('Delete'));
    await tester.pumpAndSettle();
    expect(backend.conversationDeleteTargets, isEmpty);
  });

  testWidgets('A2: chat header menu rejects actions after an SSH round trip', (
    tester,
  ) async {
    final backend = _ProjectBackend();
    final ctrl = _RealProjectsController(backend);
    await _open(tester, ctrl);
    await ctrl.refreshConversations();
    await ctrl.selectConversation('B');
    await tester.pumpAndSettle();
    final menu = find.descendant(
      of: find.byType(ChatPage),
      matching: find.byTooltip('Conversation actions'),
    );
    await tester.tap(menu);
    await tester.pumpAndSettle();

    await ctrl.selectRemoteHost('test-ssh-target');
    await ctrl.selectRemoteHost(null);
    await ctrl.selectConversation('B');
    await tester.pumpAndSettle();
    expect(ctrl.activeConversationSummary?.title, 'Local chat');

    await tester.tap(find.text('Delete conversation'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(backend.conversationDeleteTargets, isEmpty);
  });

  testWidgets('A2: rename dialog ignores replacement SSH chat', (tester) async {
    final backend = _ProjectBackend();
    final ctrl = _RealProjectsController(backend);
    await _open(tester, ctrl);
    await ctrl.refreshConversations();
    await tester.pumpAndSettle();
    await _rightClick(tester, find.text('Local chat'));
    await tester.tap(find.text('Rename'));
    await tester.pumpAndSettle();
    expect(_dialogText('Rename conversation'), findsOneWidget);

    await ctrl.selectRemoteHost('test-ssh-target');
    await tester.pumpAndSettle();
    expect(ctrl.conversations.single.cascadeId, 'B');
    expect(ctrl.conversations.single.title, 'Remote chat');

    await tester.enterText(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      ),
      'New name for the local chat',
    );
    await tester.tap(_dialogText('Save'));
    await tester.pumpAndSettle();
    expect(backend.calls('UpdateConversationAnnotations'), isEmpty);
  });

  testWidgets('context menu acts on the conversation it was opened for', (
    tester,
  ) async {
    final backend = _Backend();
    final ctrl = _Controller(backend)..sidebarConversations = [_a, _b];
    await _open(tester, ctrl);

    await _rightClick(tester, find.text(_b.title));
    ctrl.sidebarConversations = [_c, _a, _b];
    ctrl.notifyListeners();
    await tester.pumpAndSettle();

    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    await tester.tap(_dialogText('Delete'));
    await tester.pumpAndSettle();

    final deletedIds = backend
        .calls('DeleteCascadeTrajectory')
        .map((call) => call.body['cascadeId']);
    expect(deletedIds, ['B']);
  });

  testWidgets(
    'context menu ignores actions after its conversation disappears',
    (tester) async {
      final backend = _Backend();
      final ctrl = _Controller(backend)..sidebarConversations = [_b];
      await _open(tester, ctrl);

      await _rightClick(tester, find.text(_b.title));
      ctrl.sidebarConversations = [];
      ctrl.notifyListeners();
      await tester.pumpAndSettle();

      await tester.tap(find.text('Rename'));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.byType(AlertDialog), findsNothing);
    },
  );

  testWidgets('context menu acts on the project it was opened for', (
    tester,
  ) async {
    final ctrl = _Controller(_Backend())
      ..sidebarProjects = [_projectA, _projectB];
    await _open(tester, ctrl);
    await _rightClick(tester, find.text(_projectB.name));
    ctrl.sidebarProjects = [_projectB, _projectA];
    ctrl.notifyListeners();
    await tester.pumpAndSettle();

    await tester.tap(find.text('New Conversation in Project'));
    await tester.pumpAndSettle();

    expect(ctrl.draftProject?.id, _projectB.id);
  });

  testWidgets('long error banner keeps dismiss visible and chat usable', (
    tester,
  ) async {
    final ctrl = _Controller(_Backend())..bannerError = _longMessage;
    await _open(tester, ctrl, size: const Size(900, 560));
    final dismiss = find.text('Dismiss');

    expect(tester.getRect(dismiss).bottom, lessThan(560));
    expect(tester.getCenter(dismiss).dx, greaterThan(700));
    expect(tester.getSize(find.byType(ChatPage)).height, greaterThan(200));
    expect(dismiss.hitTestable(), findsOneWidget);

    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String?;
        }
        return null;
      },
    );
    addTearDown(() {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      );
    });
    await tester.tap(find.text('Copy'));
    expect(copied, _longMessage);

    await tester.tap(find.text('Details'));
    await tester.pumpAndSettle();
    expect(_dialogText(_longMessage), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(ctrl.lastError, _longMessage);

    await tester.tap(dismiss);
    await tester.pumpAndSettle();
    expect(ctrl.lastError, isNull);
  });

  testWidgets('escape dismisses the error banner', (tester) async {
    final ctrl = _Controller(_Backend())..bannerError = 'Server error';
    await _open(tester, ctrl);
    expect(find.text('Server error'), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    expect(ctrl.lastError, isNull);
    expect(find.text('Server error'), findsNothing);
  });

  testWidgets('long notice and install stage keep chat usable', (tester) async {
    final ctrl = _Controller(_Backend())..notice = _longMessage;
    await _open(tester, ctrl, size: const Size(900, 560));

    expect(tester.getRect(find.text('Dismiss')).bottom, lessThan(560));
    expect(tester.getSize(find.byType(ChatPage)).height, greaterThan(200));

    ctrl.installStage = _longMessage;
    ctrl.notifyListeners();
    await tester.pumpAndSettle();

    expect(tester.getSize(find.byType(ChatPage)).height, greaterThan(200));
    expect(find.byType(LinearProgressIndicator).hitTestable(), findsWidgets);
  });

  testWidgets('delete project asks once and ignores second click while busy', (
    tester,
  ) async {
    final backend = _Backend();
    final ctrl = _Controller(backend)..sidebarProjects = [_projectA, _projectB];
    await _open(tester, ctrl, settings: true);
    await _openProject(tester, _projectA);

    final delete = find.text('Delete Project');
    await tester.tap(delete);
    await tester.tap(delete, warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(backend.calls('DeleteProject'), isEmpty);
    expect(_dialogText('Delete project?'), findsOneWidget);
    expect(_dialogText(_projectA.name), findsOneWidget);

    await tester.tap(_dialogText('Cancel'));
    await tester.pumpAndSettle();
    expect(backend.calls('DeleteProject'), isEmpty);
    expect(find.byType(AlertDialog), findsNothing);

    final navigation = tester.widget<SettingsNavigation>(
      find.byType(SettingsNavigation),
    );
    await tester.tap(delete);
    await tester.pumpAndSettle();
    navigation.onSelect(SettingsPageId.project, _projectB.id);
    await tester.pump();
    await tester.tap(_dialogText('Delete'));
    await tester.pumpAndSettle();
    expect(backend.calls('DeleteProject'), isEmpty);
    expect(find.text(_projectB.name), findsNWidgets(2));

    await _openProject(tester, _projectA);
    await tester.tap(delete);
    await tester.pumpAndSettle();
    final confirm = _dialogText('Delete');
    await tester.tap(confirm);
    await tester.tap(confirm, warnIfMissed: false);
    await tester.pump();
    await tester.tap(delete, warnIfMissed: false);
    await tester.pump();
    expect(backend.calls('DeleteProject'), hasLength(1));
    expect(backend.calls('DeleteProject').single.body, {'id': _projectA.id});

    expect(_dialogText('Working…'), findsOneWidget);
    navigation.onSelect(SettingsPageId.project, _projectB.id);
    await tester.pump();
    backend.complete(backend.calls('DeleteProject').single.id);
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text(_projectB.name), findsNWidgets(2));
    expect(backend.calls('DeleteProject'), hasLength(1));
  });

  testWidgets(
    'delete project rejects confirmation after account or SSH changes',
    (tester) async {
      final backend = _Backend();
      final ctrl = _Controller(backend)..sidebarProjects = [_projectA];
      await _open(tester, ctrl, settings: true);
      await _openProject(tester, _projectA);
      final server = ctrl.serverStatus;
      final delete = find.text('Delete Project');

      await tester.tap(delete);
      await tester.pumpAndSettle();
      await ctrl.selectRemoteHost('test-ssh-target');
      await tester.pumpAndSettle();
      expect(ctrl.activeRemoteId, 'test-ssh-target');
      expect(ctrl.activeAccount.id, 'default');
      expect(ctrl.serverStatus.sameRunningProcess(server), isTrue);
      await tester.tap(_dialogText('Delete'));
      await tester.pumpAndSettle();
      expect(backend.calls('DeleteProject'), isEmpty);

      await tester.tap(delete);
      await tester.pumpAndSettle();
      ctrl.updateClientSettings(
        ctrl.settings.copyWith(activeAccountId: _profile.id),
      );
      await tester.pumpAndSettle();
      expect(ctrl.activeAccount.id, _profile.id);
      expect(ctrl.activeRemoteId, 'test-ssh-target');
      expect(ctrl.serverStatus.sameRunningProcess(server), isTrue);
      await tester.tap(_dialogText('Delete'));
      await tester.pumpAndSettle();
      expect(backend.calls('DeleteProject'), isEmpty);
    },
  );

  testWidgets('remove profile and delete voice model ask for confirmation', (
    tester,
  ) async {
    final backend = _Backend();
    final ctrl = _Controller(backend);
    await _open(tester, ctrl, settings: true, account: true);
    final remove = find.byTooltip('Remove profile');

    await tester.tap(remove);
    await tester.tap(remove, warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(ctrl.profileRemovals, isEmpty);
    expect(_dialogText('Remove profile?'), findsOneWidget);
    await tester.tap(_dialogText('Cancel'));
    await tester.pumpAndSettle();
    expect(ctrl.profileRemovals, isEmpty);
    expect(find.byType(AlertDialog), findsNothing);

    await tester.tap(remove);
    await tester.pumpAndSettle();
    ctrl.updateClientSettings(
      ctrl.settings.copyWith(activeAccountId: _profile.id),
    );
    await tester.pumpAndSettle();
    await tester.tap(_dialogText('Remove'));
    await tester.pumpAndSettle();
    expect(ctrl.profileRemovals, isEmpty);
    ctrl.updateClientSettings(
      ctrl.settings.copyWith(activeAccountId: 'default'),
    );
    await tester.pumpAndSettle();

    await tester.tap(remove);
    await tester.pumpAndSettle();
    final confirm = _dialogText('Remove');
    await tester.tap(confirm);
    await tester.tap(confirm, warnIfMissed: false);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(ctrl.profileRemovals, [_profile.id]);
    expect(find.byType(AlertDialog), findsOneWidget);
    ctrl.profileResponse.complete();
    await tester.pumpAndSettle();
    expect(
      ctrl.accounts.map((account) => account.id),
      isNot(contains(_profile.id)),
    );

    await tester.tap(find.text('General'));
    await tester.pumpAndSettle();
    await _checkModelDeletion(tester, ctrl, backend);
  });

  testWidgets('delete voice model holds its original target during deletion', (
    tester,
  ) async {
    final backend = _Backend();
    final ctrl = _Controller(backend);
    await _open(tester, ctrl, settings: true);
    await _checkModelDeletion(tester, ctrl, backend);
  });
}

Future<void> _checkModelDeletion(
  WidgetTester tester,
  _Controller ctrl,
  _Backend backend,
) async {
  final delete = find.text('Delete model');
  await tester.ensureVisible(delete);
  await tester.pumpAndSettle();
  await tester.tap(delete);
  await tester.pumpAndSettle();
  expect(ctrl.modelDeletions, isEmpty);
  expect(_dialogText('Delete model?'), findsOneWidget);
  expect(_dialogText('Installed test model'), findsOneWidget);
  await tester.tap(_dialogText('Cancel'));
  await tester.pumpAndSettle();
  expect(ctrl.modelDeletions, isEmpty);
  expect(find.byType(AlertDialog), findsNothing);

  await tester.tap(delete);
  await tester.pumpAndSettle();
  ctrl.updateClientSettings(
    ctrl.settings.copyWith(voiceModelId: _otherModelId),
  );
  await tester.pumpAndSettle();
  await tester.tap(_dialogText('Delete'));
  await tester.pumpAndSettle();
  expect(ctrl.modelDeletions, isEmpty);
  ctrl.updateClientSettings(ctrl.settings.copyWith(voiceModelId: _modelId));
  await tester.pumpAndSettle();

  await tester.tap(delete);
  await tester.pumpAndSettle();
  final confirm = _dialogText('Delete');
  await tester.tap(confirm);
  await tester.tap(confirm, warnIfMissed: false);
  await tester.pump();
  ctrl.updateClientSettings(
    ctrl.settings.copyWith(voiceModelId: _otherModelId),
  );
  await tester.pump();
  expect(ctrl.modelDeletions, [_modelId]);
  expect(backend.deleteModelCalls, 0);
  ctrl.modelResponse.complete();
  await tester.pumpAndSettle();
  expect(find.byType(AlertDialog), findsNothing);
  expect(backend.deleteModelCalls, 1);
  expect(backend.lastDeletedModelId, _modelId);
  expect(ctrl.settings.voiceModelId, _otherModelId);
}
