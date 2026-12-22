import 'dart:async';

import 'package:flutter/rendering.dart' show RenderViewport;
import 'package:kequi/kequi.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/models.dart';
import '../../widgets/editor_tools.dart';
import 'diff_store.dart';
import 'git_actions.dart';
import 'previews.dart';

export 'review_cache.dart' show reviewPathKey;

enum InspectorTab { overview, swarm, files, diffs, git, terminal, sidecars }

mixin InspectorSession {
  InspectorGitActions get git;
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
  bool showReviewSidebar = true;
  bool expandAllDiffHunks = false;
  bool reviewVisibilityCheckScheduled = false;
  ChatDraftTarget? fileCommentTarget;
  ChatDraftTarget? reviewCommentTarget;
  bool subagentsExpanded = false;
  bool sideQuestionsExpanded = true;
  bool sideQuestionsShowAll = false;
  bool bgTasksExpanded = false;
  bool bgTasksShowAll = false;
  bool goalsExpanded = false;
  bool artifactsExpanded = false;
  bool artifactsShowAll = false;
  void updatePanel(VoidCallback update);
  void ensureEditorSynced(AgyController ctrl);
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
  void Function()? get onNewSideQuestion;
  void Function()? get onOpenPlugins;
  void Function(String)? get onOpenSideQuestion;
  void Function(InspectorTab) get onTabChanged;
}
