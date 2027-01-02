import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../controllers/terminal.dart';
import '../controllers/workspace.dart';
import '../models.dart';
import '../services/git.dart';
import '../services/review.dart';

mixin WorkspaceApi {
  @protected
  WorkspaceController get workspaceController;

  @protected
  GitService get gitService;

  @protected
  ReviewService get reviewService;

  @protected
  TerminalController get terminalController;

  List<String> get trackedWorkspaces => workspaceController.trackedWorkspaces;

  String? get currentDirUri => workspaceController.currentDirUri;

  List<WorkspaceEntry> get dirEntries => workspaceController.dirEntries;

  int get workspaceGeneration => workspaceController.workspaceGeneration;

  String? get openedFileUri => workspaceController.openedFileUri;

  String get openedFileContent => workspaceController.openedFileContent;

  List<int>? get openedFileBase => workspaceController.openedFileBase;

  bool get openedFileRemote => workspaceController.openedFileRemote;

  bool isFileDirty(String uri) => workspaceController.isFileDirty(uri);

  bool get openedFileDirty => workspaceController.openedFileDirty;

  bool get openedFileReadOnlyEncoding =>
      workspaceController.openedFileReadOnlyEncoding;

  bool get openedFileReadOnly => workspaceController.openedFileReadOnly;

  int get fileOpenRequest => workspaceController.openRequest;

  int? fileEditRevision(String uri) =>
      workspaceController.fileEditRevision(uri);

  bool get savingOpenedFile => workspaceController.savingOpenedFile;

  ({List<int>? disk, String target, bool remote})? get openedFileConflict =>
      workspaceController.openedFileConflict;

  FilePreviewKind get openedFileKind => workspaceController.openedFileKind;

  int? get openedFileSizeBytes => workspaceController.openedFileSizeBytes;

  int? get openedFileHighlightStart =>
      workspaceController.openedFileHighlightStart;

  int? get openedFileHighlightEnd => workspaceController.openedFileHighlightEnd;

  bool get canNavigateFileBack => workspaceController.canNavigateFileBack;

  bool get canNavigateFileForward => workspaceController.canNavigateFileForward;

  Future<void> navigateFileBack() => workspaceController.navigateFileBack();

  Future<void> navigateFileForward() =>
      workspaceController.navigateFileForward();

  List<String> get searchResults => workspaceController.searchResults;

  @protected
  ClientSettings get settings;

  VcsState get vcsState => workspaceController.vcsState;

  String? get activeVcsWorkspaceUri =>
      workspaceController.activeCloudConversationId != null
      ? workspaceController.activeCloudWorkspaceUri
      : settings.activeWorkspaceUri;

  bool get gitWorkingTreeBusy => workspaceController.gitWorkingTreeBusy;

  Future<void> refreshWorkspaces() => workspaceController.refreshWorkspaces();

  Future<void> openWorkspace(String fsPathOrUri) =>
      workspaceController.openWorkspace(fsPathOrUri);

  Future<void> loadDirectory(String dirUri) =>
      workspaceController.loadDirectory(dirUri);

  Future<void> openFile(String fileUri, {bool recordHistory = true}) =>
      workspaceController.openFile(fileUri, recordHistory: recordHistory);

  Future<String?> resolveUrlArtifact(String fileUri, {String? knownUrl}) =>
      workspaceController.resolveUrlArtifact(fileUri, knownUrl: knownUrl);

  Future<({bool ok, Uint8List? bytes, String? error})> readRemoteFileBytes(
    String fileUri,
  ) => workspaceController.readRemoteFileBytes(fileUri);

  Future<({bool ok, int bytes, String? error})> downloadRemoteFile(
    String fileUri,
    String destinationPath,
  ) => workspaceController.downloadRemoteFile(fileUri, destinationPath);

  Future<bool> openUrlArtifact(String fileUri, {String? knownUrl});

  void closeOpenedFile() => workspaceController.closeOpenedFile();

  void updateOpenedFileContent(String next) =>
      workspaceController.updateOpenedFileContent(next);

  Future<void> saveOpenedFile() => workspaceController.saveOpenedFile();

  Future<bool> discardOpenedFileEdits() =>
      workspaceController.discardOpenedFileEdits();

  Future<bool> discardFileEdits(String uri) =>
      workspaceController.discardFileEdits(uri);

  void keepOpenedFileEditsAfterComparison(
    String uri,
    ({List<int>? disk, String target, bool remote}) comparison,
  ) => workspaceController.keepOpenedFileEditsAfterComparison(uri, comparison);

  Future<List<String>> queryWorkspaceFiles(String query) =>
      workspaceController.queryWorkspaceFiles(query);

  Future<void> searchFilesInWorkspace(String query) =>
      workspaceController.searchFilesInWorkspace(query);

  Future<List<LspLocation>> lspGetDefinition({
    required String fileUri,
    required int line,
    required int column,
  }) => workspaceController.lspGetDefinition(
    fileUri: fileUri,
    line: line,
    column: column,
  );

  Future<LspReferencesResult> lspGetReferences({
    required String fileUri,
    required int line,
    required int column,
    bool includeDeclaration = true,
  }) => workspaceController.lspGetReferences(
    fileUri: fileUri,
    line: line,
    column: column,
    includeDeclaration: includeDeclaration,
  );

  Future<LspHoverResult?> lspGetHover({
    required String fileUri,
    required int line,
    required int column,
  }) => workspaceController.lspGetHover(
    fileUri: fileUri,
    line: line,
    column: column,
  );

  WorkspaceTrustStatus? workspaceTrustFor(String? pathOrUri) =>
      workspaceController.workspaceTrustFor(pathOrUri);

  Future<WorkspaceTrustStatus?> setWorkspaceTrust({
    required List<String> paths,
    required bool trusted,
    String? projectId,
  }) => workspaceController.setWorkspaceTrust(
    paths: paths,
    trusted: trusted,
    projectId: projectId,
  );

  bool isCurrentVcsSnapshot(VcsState snapshot) =>
      workspaceController.isCurrentVcsSnapshot(snapshot);

  @visibleForTesting
  Future<({bool ok, String output})> Function(List<String>, String)?
  get debugGitRunner => gitService.debugGitRunner;

  @visibleForTesting
  set debugGitRunner(
    Future<({bool ok, String output})> Function(List<String>, String)? value,
  ) => gitService.debugGitRunner = value;

  @visibleForTesting
  Future<ProcessResult> Function(String)? get debugGitRootRunner =>
      gitService.debugGitRootRunner;

  @visibleForTesting
  set debugGitRootRunner(Future<ProcessResult> Function(String)? value) =>
      gitService.debugGitRootRunner = value;

  Future<bool> gitStage(String path, {VcsState? snapshot}) =>
      gitService.gitStage(path, snapshot: snapshot);

  Future<bool> gitUnstage(String path, {VcsState? snapshot}) =>
      gitService.gitUnstage(path, snapshot: snapshot);

  Future<({bool ok, String output})> gitStageResult(
    String path, {
    VcsState? snapshot,
  }) => gitService.gitStageResult(path, snapshot: snapshot);

  Future<({bool ok, String output})> gitUnstageResult(
    String path, {
    VcsState? snapshot,
  }) => gitService.gitUnstageResult(path, snapshot: snapshot);

  Future<bool> gitCommit(String message) => gitService.gitCommit(message);

  Future<String?> generateCommitMessage() => gitService.generateCommitMessage();

  Future<({bool ok, String output})> gitFetch() => gitService.gitFetch();

  Future<({bool ok, String output})> gitPull() => gitService.gitPull();

  Future<({bool ok, String output})> gitPush() => gitService.gitPush();

  Future<List<({String name, bool isCurrent})>> gitListBranches() =>
      gitService.gitListBranches();

  Future<List<({String name, bool isCurrent})>> gitListBranchesForRepo(
    String expectedRepoPath,
  ) async {
    if (!gitService.matchesActiveRepo(expectedRepoPath)) return const [];
    final expectedWs = gitService.activeRepoFsPath;
    final branches = await gitListBranches();
    if (expectedWs == null ||
        gitService.activeRepoFsPath != expectedWs ||
        !gitService.matchesActiveRepo(expectedRepoPath)) {
      return const [];
    }
    return branches;
  }

  Future<({bool ok, String output})> gitCheckoutBranch(String name) =>
      gitService.gitCheckoutBranch(name);

  Future<({bool ok, String output})> gitCheckoutBranchForRepo(
    String name,
    String expectedRepoPath,
  ) {
    if (!gitService.matchesActiveRepo(expectedRepoPath)) {
      return Future.value((
        ok: false,
        output: 'Active workspace does not match selected project',
      ));
    }
    return gitCheckoutBranch(name);
  }

  Future<({bool ok, String output})> gitCreateBranch(String name) =>
      gitService.gitCreateBranch(name);

  Future<({bool ok, String output})> gitDiscardFile(
    String relPath, {
    VcsState? snapshot,
    Future<bool> Function()? confirmDelete,
    Future<bool> Function()? confirmDiscard,
    bool Function()? isCurrent,
    @visibleForTesting FutureOr<void> Function()? debugBeforeIndexCheck,
  }) => gitService.gitDiscardFile(
    relPath,
    snapshot: snapshot,
    confirmDelete: confirmDelete,
    confirmDiscard: confirmDiscard,
    isCurrent: isCurrent,
    debugBeforeIndexCheck: debugBeforeIndexCheck,
  );

  Future<({List<int>? original, List<int>? modified})?> gitChangeDiff(
    VcsState snapshot,
    VcsChangeItem change,
  ) => gitService.gitChangeDiff(snapshot, change);

  Future<List<({String hash, String subject, String author, String when})>>
  gitLog({int limit = 20}) => gitService.gitLog(limit: limit);

  Future<({bool ok, String output})> gitStashPush([String message = '']) =>
      gitService.gitStashPush(message);

  Future<({bool ok, String output})> gitStashPop() => gitService.gitStashPop();

  Future<CommitDetails?> getCommitDetails(
    String commitId, {
    String? workspaceUri,
  }) => gitService.getCommitDetails(commitId, workspaceUri: workspaceUri);

  Future<List<GitHubPullRequestStatus>> getGitHubPullRequests(
    List<GitHubPullRequestRef> refs,
  ) => gitService.getGitHubPullRequests(refs);

  Future<({bool ok, String? error})> deleteWorktree({
    required String worktreeDirUri,
    String? repoUri,
  }) => gitService.deleteWorktree(
    worktreeDirUri: worktreeDirUri,
    repoUri: repoUri,
  );

  Future<({bool ok, String? error})> checkoutCommit(
    String commitId, {
    String? workspaceUri,
    String? mode,
  }) => gitService.checkoutCommit(
    commitId,
    workspaceUri: workspaceUri,
    mode: mode,
  );

  Future<List<RepoInfoItem>> getRepoInfos(List<String> repoUris) =>
      gitService.getRepoInfos(repoUris);

  Future<bool> revertFileDiff(FileDiffItem diff, {String? patched}) =>
      reviewService.revertFileDiff(diff, patched: patched);

  Future<bool> discardFileChanges(List<String> uris, {String? workspaceUri}) =>
      reviewService.discardFileChanges(uris, workspaceUri: workspaceUri);

  List<TerminalSession> get terminals => terminalController.terminals;

  String? get activeTerminalId => terminalController.activeTerminalId;

  TerminalSession? get activeTerminal => terminalController.activeTerminal;

  int get terminalGeneration => terminalController.terminalGeneration;

  String terminalDraft(String terminalId) =>
      terminalController.terminalDraft(terminalId);

  void setTerminalDraft(String terminalId, String text) =>
      terminalController.setTerminalDraft(terminalId, text);

  Future<void> refreshTerminals() => terminalController.refreshTerminals();

  Future<void> createTerminal() => terminalController.createTerminal();

  void selectTerminal(String terminalId) =>
      terminalController.selectTerminal(terminalId);

  Future<void> sendTerminalInput(String terminalId, String input) =>
      terminalController.sendTerminalInput(terminalId, input);

  Future<void> resizeTerminal(String terminalId, int cols, int rows) =>
      terminalController.resizeTerminal(terminalId, cols, rows);

  void clearTerminalOutput(String terminalId) =>
      terminalController.clearTerminalOutput(terminalId);

  bool canSendTerminalInput(String terminalId) =>
      terminalController.canSendTerminalInput(terminalId);

  Future<void> closeTerminal(String terminalId) =>
      terminalController.closeTerminal(terminalId);
}
