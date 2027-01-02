import 'dart:async';

import 'package:flutter/rendering.dart' show RenderViewport;
import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/models.dart';
import '../../widgets/editor_tools.dart';
import 'diff_store.dart';
import 'git_actions.dart';
import 'previews.dart';

export 'review_cache.dart' show reviewPathKey;

enum InspectorTab {
  overview,
  swarm,
  files,
  diffs,
  git,
  terminal,
  backgroundTasks,
  sidecars,
  memrova,
}

abstract interface class OverviewHost {
  ReviewDiffStore get diffs;
  bool get subagentsExpanded;
  set subagentsExpanded(bool value);
  bool get pullRequestsExpanded;
  set pullRequestsExpanded(bool value);
  bool get sideQuestionsExpanded;
  set sideQuestionsExpanded(bool value);
  bool get sideQuestionsShowAll;
  set sideQuestionsShowAll(bool value);
  bool get bgTasksExpanded;
  set bgTasksExpanded(bool value);
  bool get bgTasksShowAll;
  set bgTasksShowAll(bool value);
  bool get goalsExpanded;
  set goalsExpanded(bool value);
  bool get artifactsExpanded;
  set artifactsExpanded(bool value);
  bool get artifactsShowAll;
  set artifactsShowAll(bool value);
  Set<String> get hiddenOverviewSections;
  void updatePanel(VoidCallback update);
  void Function(InspectorTab) get onTabChanged;
  void Function()? get onOpenPlugins;
  void Function(String)? get onOpenSideQuestion;
  void Function()? get onNewSideQuestion;
  void Function(String? taskId)? get onOpenBackgroundTask;
}

mixin InspectorSession implements OverviewHost {
  InspectorGitActions get git;
  @override
  ReviewDiffStore get diffs;
  FilePreviews get previews;
  final CodeEditingController editorCtrl = CodeEditingController();
  final FocusNode editorFocusNode = FocusNode();
  final TextEditingController searchCtrl = TextEditingController();
  final FocusNode searchFocusNode = FocusNode();
  final TextEditingController findCtrl = TextEditingController();
  final FocusNode findFocusNode = FocusNode();
  final TextEditingController replaceCtrl = TextEditingController();
  final ScrollController diffScrollCtrl = SmoothScrollController();
  final List<String> openFileTabs = [];
  bool previewMode = true;
  bool editMode = false;
  bool fileFindOpen = false;
  bool workspaceGrepMode = false;
  String? filenameSearchWorkspaceUri;
  int workspaceSearchRequest = 0;
  bool grepSearching = false;
  List<WorkspaceGrepHit> grepHits = const [];
  String? splitFileUri;
  String splitFileContent = '';
  bool splitTerminalMode = false;
  String? secondaryTerminalId;
  int terminalViewRevision = 0;
  final ValueNotifier<int> terminalSearchRequests = ValueNotifier(0);
  bool showReviewSidebar = true;
  bool showReviewSidebarNarrow = false;
  bool wrapReviewLines = true;
  bool showFilesSidebar = true;
  bool showFilesSidebarNarrow = false;
  final GlobalKey filesSidebarKey = GlobalKey();
  bool filesArtifactsExpanded = true;
  bool filesWorkspaceExpanded = true;
  bool expandAllDiffHunks = false;
  bool reviewVisibilityCheckScheduled = false;
  bool confirmingRevertHunk = false;
  ChatDraftTarget? fileCommentTarget;
  ChatDraftTarget? reviewCommentTarget;
  @override
  bool subagentsExpanded = false;
  @override
  bool pullRequestsExpanded = true;
  @override
  bool sideQuestionsExpanded = true;
  @override
  bool sideQuestionsShowAll = false;
  @override
  bool bgTasksExpanded = false;
  @override
  bool bgTasksShowAll = false;
  @override
  bool goalsExpanded = false;
  @override
  bool artifactsExpanded = false;
  @override
  bool artifactsShowAll = false;
  @override
  final Set<String> hiddenOverviewSections = {};
  @override
  void updatePanel(VoidCallback update);
  void ensureEditorSynced(AgyController ctrl, {bool preserveDirty = false});
  RenderViewport? reviewViewport();
  void scrollToDiffFile(String uri);
  Future<void> pickFolder();
  Future<void> showFileContextMenu(
    BuildContext context,
    WorkspaceEntry entry,
    Offset globalPos, {
    required bool expanded,
    required VoidCallback onOpen,
  });
  (AgyController, int, String?, String?) currentFileSearchScope(
    AgyController ctrl,
  );
  void resetWorkspaceSearch();
  bool isCurrentWorkspaceSearch(
    int request,
    (AgyController, int, String?, String?) scope,
  );
  Future<void> runWorkspaceSearch(AgyController ctrl, String query);
  Future<void> runSymbolLookup(
    BuildContext context,
    AgyController ctrl, {
    required bool definitionsOnly,
  });
  Future<void> runSymbolHover(BuildContext context, AgyController ctrl);
  void replaceInFile({required bool all});
  void openFileFind();
  Future<void> compareFileConflict(AgyController ctrl);
  Widget buildFilenameSearchResults(AgyController ctrl, String workspaceUri);
  String relativeDirFor(String uri, AgyController ctrl);
  List<({int stepIndex, String label, Set<String> fileUris})>
  collectReviewTurns(AgyController ctrl);
  bool get mounted;
  InspectorTab get activeTab;
  AgyController get controller;
  bool Function()? get isTerminalVisible;
  @override
  void Function()? get onNewSideQuestion;
  @override
  void Function()? get onOpenPlugins;
  @override
  void Function(String)? get onOpenSideQuestion;
  @override
  void Function(InspectorTab) get onTabChanged;
}
