import 'package:material_ui/material_ui.dart';

import '../../core/agy_controller.dart';
import '../../core/models.dart';
import '../pages/inspector_panel.dart';
import '../widgets/plugin_chat_widgets.dart';

enum ShellSection { chat, tools }

mixin ShellNavigation {
  final TextEditingController searchCtrl = TextEditingController();
  final FocusNode sidebarSearchFocus = FocusNode();
  ShellSection section = ShellSection.chat;
  int extensionsTab = 1;
  String? focusedPluginId;
  String? focusedSidecarId;
  String? focusedSidecarViewPath;
  String? focusedBackgroundTaskId;
  FocusedMcpApp? focusedMcpApp;
  bool settingsOpen = false;
  bool searchOpen = false;
  bool projectsSectionExpanded = true;
  bool conversationsSectionExpanded = true;
  bool sortProjectsAlpha = false;
  bool hideEmptyProjects = false;
  bool sidebarGroupByTime = false;
  bool emptyProjectsExpanded = false;
  bool inspectorOpen = false;
  bool overviewOpen = false;
  String? inspectorPreferredSplitId;
  InspectorTab inspectorTab = InspectorTab.files;
  bool inspectorExpanded = false;
  String? focusDiffUri;
  String searchQuery = '';
  String sidebarFilter = 'all';
  final Set<String> expandedProjects = {};
  bool initializedProjectExpansion = false;
  String mcpAppSessionKey(AgyController ctrl);
  Future<void> createNewProject(AgyController ctrl);
  void toggleSidebar();
  void toggleSidebarSearch();
  Future<void> openSettings({bool openAccount = false});
  void openInspectorTab(InspectorTab tab);
  void openBackgroundTask(String? taskId);
  void openReviewForFile(String uri);
  void openCustomization(String dirOrId);
  void openSidecarPanel(String sidecarId, String viewPath);
  void openMcpAppInSidePane(
    McpAppViewInfo view,
    String serverName,
    String toolName, {
    String toolArgsJson = '{}',
    String? cascadeId,
  });
  void runSuggestedPrompt(String prompt);
  void openConversationById(String id);
  void openSplitConversation(
    AgyController ctrl,
    String id, {
    bool isSideQuestion = false,
  });
  void pinExtraConversation(AgyController ctrl, String id) =>
      openSplitConversation(ctrl, id);
  bool isTerminalVisible();
  void updateShell(VoidCallback update);
  Future<void> promptRename(
    BuildContext context,
    AgyController ctrl,
    ConversationSummary item,
  );
  Future<void> copyConversationMarkdown(
    BuildContext context,
    AgyController ctrl,
    String cascadeId,
  );
  Future<void> revealInFileManager(String fsPath);
}
