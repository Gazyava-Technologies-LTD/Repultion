import 'package:agy_client/core/agy_ffi.dart';
import 'package:agy_client/core/models.dart';

import 'fake_backend.dart';
import 'test_controller.dart';

const sweepProjectName = 'Desktop workspace preview';
const sweepAccountEmail = 'research.workspace@example.test';
const sweepPluginName = 'Workspace tools';
const _workspaceUri = 'file:///layout-sweep-workspace';
const _fileName = 'desktop_layout_preview.dart';
const _fileUri = '$_workspaceUri/lib/$_fileName';

class LayoutSweepController extends HermeticTestController {
  LayoutSweepController({this.uiLanguage = 'en'})
    : super(backend: FakeNativeBackend(nativeLoaded: false));

  final String uiLanguage;
  bool _conversationOpen = false;

  void showConversation() {
    _conversationOpen = true;
    notifyListeners();
  }

  @override
  String? get activeCascadeId => _conversationOpen ? 'main' : null;

  @override
  ClientSettings get settings =>
      ClientSettings(activeWorkspaceUri: _workspaceUri, uiLanguage: uiLanguage);

  @override
  List<ProjectItem> get projects => const [
    ProjectItem(
      id: 'sweep',
      name: sweepProjectName,
      workspaceUris: [_workspaceUri],
      conversationIds: ['main'],
    ),
  ];

  @override
  List<ProjectItem> get visibleProjects => projects;

  @override
  List<ConversationSummary> get conversations => const [
    ConversationSummary(
      cascadeId: 'main',
      trajectoryId: 'main-trajectory',
      title: 'Review the desktop layout and command output',
      workspaceName: sweepProjectName,
      stepCount: 6,
    ),
  ];

  @override
  List<AccountProfile> get accounts => const [
    AccountProfile(
      id: 'default',
      appDataDir: 'default',
      email: sweepAccountEmail,
      planName: 'Google AI Pro',
      isPro: true,
    ),
    AccountProfile(id: 'alternate', appDataDir: 'alternate', label: 'Personal'),
  ];

  @override
  AccountProfile get activeAccount => accounts.first;

  @override
  List<AccountProfile> get sortedAccounts => accounts;

  @override
  List<AccountProfile> get proAccounts => [activeAccount];

  @override
  List<ModelOption> get models => const [
    ModelOption(label: 'Gemini 3.1 Pro (High)', id: 'gemini'),
    ModelOption(label: 'Claude Sonnet 4.6', id: 'claude'),
  ];

  @override
  ModelOption get selectedModelOption => models.first;

  @override
  List<ChatStep> get activeSteps => !_conversationOpen
      ? const []
      : const [
          ChatStep(
            index: 0,
            kind: ChatStepKind.userInput,
            rawType: 'USER_INPUT',
            status: 'DONE',
            text: 'Review the desktop layout.',
          ),
          ChatStep(
            index: 1,
            kind: ChatStepKind.plannerResponse,
            rawType: 'PLANNER_RESPONSE',
            status: 'DONE',
            thinking: 'Compare the viewport with the intrinsic widget sizes.',
            thinkingDuration: Duration(seconds: 4),
          ),
          ChatStep(
            index: 2,
            kind: ChatStepKind.mcpTool,
            rawType: 'MCP_TOOL',
            status: 'DONE',
            title: 'Inspect the desktop workspace',
            subtitle: 'workspace-tools',
            codeOrOutput: '{"result": "Found the viewport settings."}',
          ),
          ChatStep(
            index: 3,
            kind: ChatStepKind.codeAction,
            rawType: 'CODE_ACTION',
            status: 'DONE',
            title: 'Update the viewport defaults',
            fileUri: _fileUri,
            codeOrOutput: '- const width = 1280;\n+ const width = 1340;',
          ),
          ChatStep(
            index: 4,
            kind: ChatStepKind.plannerResponse,
            rawType: 'PLANNER_RESPONSE',
            status: 'DONE',
            text: 'Updated the viewport defaults in `desktop_layout_preview.dart`.',
          ),
          ChatStep(
            index: 5,
            kind: ChatStepKind.runCommand,
            rawType: 'RUN_COMMAND',
            status: 'PENDING',
            title: 'Run the desktop tests',
            codeOrOutput: 'flutter test --no-pub test/ui',
            waitingForInteraction: true,
            requestedInteraction: {'runCommand': <String, dynamic>{}},
          ),
        ];

  @override
  List<FileDiffItem> get activeDiffs => !_conversationOpen
      ? const []
      : const [
          FileDiffItem(
            uri: _fileUri,
            originalContent: 'const width = 1280;\n',
            modifiedContent: 'const width = 1340;\n',
            hasModelEdited: true,
          ),
        ];

  @override
  String get currentDirUri => _workspaceUri;

  @override
  List<WorkspaceEntry> get dirEntries => const [
    WorkspaceEntry(uri: _fileUri, name: _fileName, isDirectory: false),
  ];

  @override
  VcsState get vcsState => const VcsState(
    currentRef: 'feature/desktop-layout-preview',
    commitsAhead: 2,
    workingChanges: [VcsChangeItem(path: 'lib/$_fileName', status: 'M')],
  );

  @override
  List<PluginItem> get plugins => const [
    PluginItem(
      id: 'workspace-tools',
      name: sweepPluginName,
      description: 'Inspect workspace files and desktop configuration.',
      version: '1.2.0',
    ),
  ];

  @override
  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, dynamic> body = const {},
    String service = kLanguageServerService,
    Duration timeout = const Duration(seconds: 60),
  ]) async => switch (method) {
    'StartCascade' => {'cascadeId': 'side-question'},
    'ListTerminals' => {
      'terminals': [
        {'terminalId': 'one', 'title': 'Desktop workspace terminal'},
      ],
    },
    _ => const {},
  };
}
