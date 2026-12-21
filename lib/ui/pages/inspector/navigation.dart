import 'dart:async';
import 'dart:io';

import 'package:flutter/rendering.dart' show RenderViewport;
import 'package:kequi/kequi.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/models.dart';
import '../../widgets/code_syntax.dart';
import '../../widgets/editor_tools.dart';

import 'review_cache.dart';
import 'git_scope.dart';
import 'images.dart';

enum InspectorTab { overview, swarm, files, diffs, git, terminal, sidecars }

String reviewPathKey(String path) =>
    Platform.isWindows ? path.replaceAll('\\', '/').toLowerCase() : path;

mixin InspectorSession {
  final CodeEditingController editorCtrl = CodeEditingController();
  final FocusNode editorFocusNode = FocusNode();
  final TextEditingController searchCtrl = TextEditingController();
  final FocusNode searchFocusNode = FocusNode();
  final TextEditingController findCtrl = TextEditingController();
  final FocusNode findFocusNode = FocusNode();
  final TextEditingController replaceCtrl = TextEditingController();
  final TextEditingController commitCtrl = TextEditingController();
  final ScrollController diffScrollCtrl = SmoothScrollController();
  String? selectedDiffUri;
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
  int? selectedTurnStepIndex;
  final Set<String> collapsedDiffUris = {};
  final Map<String, ReviewDiffSnapshot> acceptedDiffsByUri = {};
  GlobalKey<VirtualizedReviewDiffListState> reviewListKey = GlobalKey();
  ({String? cascadeId, int added, int removed})? lastStableOverviewTotals;
  final reviewImageCache = ReviewImageCache();
  final diffJobs = <String, ReviewDiffCacheEntry>{};
  final reviewDiffRequests = <String>{};
  // Avoid recomputing evicted results on every frame of the same view.
  final oversizedDiffUris = <String>{};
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
  List<({String path, String branch})> worktrees = const [];
  String? worktreesRepoPath;
  bool loadingWorktrees = false;
  List<({String name, bool isCurrent})> gitBranches = const [];
  List<({String hash, String subject, String author, String when})> gitCommits =
      const [];
  bool gitMetaRequested = false;
  String? gitInlineDiffPath;
  String gitInlineDiffOrig = '';
  String gitInlineDiffMod = '';
  ComputedDiff? gitInlineDiff;
  String? gitInlineDiffMessage;
  GitScope? gitScope;
  bool get gitBusy;
  void updatePanel(VoidCallback update);
  bool isGitScopeCurrent(GitScope scope);
  Future<void> withGitAction(
    GitScope scope,
    Future<void> Function(bool Function() isCurrent) action,
  );
  void ensureEditorSynced(AgyController ctrl);
  RenderViewport? reviewViewport();
  void scrollToDiffFile(String uri);
  ComputedDiff? cachedDiffOrScheduleAsync(
    FileDiffItem d, {
    bool schedule = true,
  });

  /// Lightweight `(added, removed)` lookup for Overview that never evicts or
  /// re-queues heavy `ComputedDiff` rows, eliminating random Review count jumps.
  ({int added, int removed})? diffStatsOrScheduleAsync(FileDiffItem d);
  bool diffFailed(String uri);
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
  Widget buildImagePreview(BuildContext context, String fsPath, int? sizeBytes);
  Widget buildBinaryFileCard(
    BuildContext context,
    String fsPath,
    int? sizeBytes,
  );
  Set<int> addedLinesForUri(AgyController ctrl, String uri);
  Widget buildRichFilePreview(
    BuildContext context,
    String uri,
    String content,
    double codeFontSize,
  );
  String relativeDirFor(String uri, AgyController ctrl);
  List<({int stepIndex, String label, Set<String> fileUris})>
  collectReviewTurns(AgyController ctrl);
  Future<void> showQuickCommitDialog(BuildContext context, AgyController ctrl);
  Future<void> loadGitWorktrees(
    GitScope scope,
    String repoPath, {
    bool force = false,
  });
  Future<void> createWorktreeDialog(
    BuildContext context,
    GitScope scope,
    String repoPath,
  );
  Future<void> refreshGitMeta(GitScope scope);
  Future<void> runGitAction(
    BuildContext context,
    GitScope scope,
    String label,
    Future<({bool ok, String output})> Function(bool Function() isCurrent) run,
  );
  void invalidateGitInlineDiff();
  Future<void> openGitInlineDiff(
    GitScope scope,
    VcsState snapshot,
    VcsChangeItem change,
  );
  Future<void> showCreateBranchDialog(BuildContext context, GitScope scope);
  bool get mounted;
  InspectorTab get activeTab;
  AgyController get controller;
  bool Function()? get isTerminalVisible;
  void Function()? get onNewSideQuestion;
  void Function()? get onOpenPlugins;
  void Function(String)? get onOpenSideQuestion;
  void Function(InspectorTab) get onTabChanged;
}
