import 'parsing.dart';

class FileDiffItem {
  const FileDiffItem({
    required this.uri,
    this.originalContent = '',
    this.modifiedContent = '',
    this.isArtifactFile = false,
    this.isNewFile = false,
    this.isNoop = false,
    this.hasModelEdited = false,
  });

  final String uri;
  final String originalContent;
  final String modifiedContent;
  final bool isArtifactFile;
  // Empty originalContent alone cannot distinguish creation from an empty file.
  final bool isNewFile;
  final bool isNoop;
  final bool hasModelEdited;

  String get displayName => shortFileName(uri);

  factory FileDiffItem.fromJson(Map<String, dynamic> json) => FileDiffItem(
        uri: json['uri']?.toString() ?? '',
        originalContent: json['originalContent']?.toString() ?? '',
        modifiedContent: json['modifiedContent']?.toString() ?? '',
        isArtifactFile: json['isArtifactFile'] == true,
        isNewFile: json['isNewFile'] == true,
        isNoop: json['isNoop'] == true,
        hasModelEdited: json['hasModelEdited'] == true,
      );
}

class TurnDiffResult {
  const TurnDiffResult({
    this.fileDiffs = const [],
    this.totalAdditions = 0,
    this.totalDeletions = 0,
    this.userInput = '',
    this.turnStartIndex,
    this.turnEndIndexExclusive,
  });

  final List<FileDiffItem> fileDiffs;
  final int totalAdditions;
  final int totalDeletions;
  final String userInput;
  final int? turnStartIndex;
  final int? turnEndIndexExclusive;

  factory TurnDiffResult.fromJson(Map<String, dynamic> json) {
    final diffs = <FileDiffItem>[];
    final rawDiffs = json['fileDiffs'] ?? json['file_diffs'];
    if (rawDiffs is Map) {
      for (final entry in rawDiffs.entries) {
        final key = entry.key.toString();
        final value = entry.value;
        if (value is Map<String, dynamic>) {
          final merged = value.containsKey('uri')
              ? value
              : <String, dynamic>{...value, 'uri': key};
          final item = FileDiffItem.fromJson(merged);
          if (!item.isNoop && item.uri.isNotEmpty) diffs.add(item);
        }
      }
    } else if (rawDiffs is List) {
      for (final value in rawDiffs) {
        if (value is Map<String, dynamic>) {
          final item = FileDiffItem.fromJson(value);
          if (!item.isNoop && item.uri.isNotEmpty) diffs.add(item);
        }
      }
    }
    return TurnDiffResult(
      fileDiffs: List<FileDiffItem>.unmodifiable(diffs),
      totalAdditions:
          (json['totalAdditions'] ?? json['total_additions'] as num?)?.toInt() ??
          0,
      totalDeletions:
          (json['totalDeletions'] ?? json['total_deletions'] as num?)?.toInt() ??
          0,
      userInput:
          (json['userInput'] ?? json['user_input'])?.toString() ?? '',
      turnStartIndex:
          (json['turnStartIndex'] ?? json['turn_start_index'] as num?)?.toInt(),
      turnEndIndexExclusive:
          (json['turnEndIndexExclusive'] ??
                  json['turn_end_index_exclusive'] as num?)
              ?.toInt(),
    );
  }
}

class CommitChangedFile {
  const CommitChangedFile({
    required this.uri,
    this.operation = '',
    this.originalUri = '',
    this.additions = 0,
    this.deletions = 0,
  });

  final String uri;
  final String operation;
  final String originalUri;
  final int additions;
  final int deletions;

  String get displayName => shortFileName(uri);

  factory CommitChangedFile.fromJson(Map<String, dynamic> json) {
    final stats = json['stats'] as Map<String, dynamic>?;
    return CommitChangedFile(
      uri: (json['uri'] ?? '').toString(),
      operation: (json['operation'] ?? '').toString(),
      originalUri:
          (json['originalUri'] ?? json['original_uri'] ?? '').toString(),
      additions: (stats?['additions'] as num?)?.toInt() ?? 0,
      deletions: (stats?['deletions'] as num?)?.toInt() ?? 0,
    );
  }
}

class CommitDetails {
  const CommitDetails({
    required this.commitId,
    this.changedFiles = const [],
    this.parentCommitIds = const [],
    this.additions = 0,
    this.deletions = 0,
  });

  final String commitId;
  final List<CommitChangedFile> changedFiles;
  final List<String> parentCommitIds;
  final int additions;
  final int deletions;

  factory CommitDetails.fromJson(String commitId, Map<String, dynamic> json) {
    final rawFiles =
        (json['changedFiles'] ?? json['changed_files']) as List<dynamic>? ??
        const [];
    final rawParents =
        (json['parentCommitIds'] ?? json['parent_commit_ids'])
            as List<dynamic>? ??
        const [];
    final stats = json['stats'] as Map<String, dynamic>?;
    return CommitDetails(
      commitId: commitId,
      changedFiles: List<CommitChangedFile>.unmodifiable(
        rawFiles
            .whereType<Map<String, dynamic>>()
            .map(CommitChangedFile.fromJson),
      ),
      parentCommitIds: List<String>.unmodifiable(
        rawParents.map((e) => e.toString()).where((s) => s.isNotEmpty),
      ),
      additions: (stats?['additions'] as num?)?.toInt() ?? 0,
      deletions: (stats?['deletions'] as num?)?.toInt() ?? 0,
    );
  }
}

class GitHubPullRequestRef {
  const GitHubPullRequestRef({
    this.host = 'github.com',
    required this.owner,
    required this.repo,
    required this.number,
  });

  final String host;
  final String owner;
  final String repo;
  final int number;

  Map<String, dynamic> toJson() => {
    'host': host,
    'owner': owner,
    'repo': repo,
    'number': number,
  };

  static final RegExp _prUrlRe = RegExp(
    r'^https?://([^/]+)/([^/]+)/([^/]+)/pull/(\d+)',
    caseSensitive: false,
  );

  static GitHubPullRequestRef? fromUrl(String url) {
    final match = _prUrlRe.firstMatch(url.trim());
    if (match == null) return null;
    final numVal = int.tryParse(match.group(4) ?? '');
    if (numVal == null || numVal <= 0) return null;
    return GitHubPullRequestRef(
      host: match.group(1)!,
      owner: match.group(2)!,
      repo: match.group(3)!,
      number: numVal,
    );
  }
}

class GitHubPullRequestStatus {
  const GitHubPullRequestStatus({
    this.host = 'github.com',
    this.owner = '',
    this.repo = '',
    this.number = 0,
    this.url = '',
    this.title = '',
    this.state = '',
    this.reviewState = '',
    this.draft = false,
    this.merged = false,
    this.errorMessage = '',
  });

  final String host;
  final String owner;
  final String repo;
  final int number;
  final String url;
  final String title;
  final String state;
  final String reviewState;
  final bool draft;
  final bool merged;
  final String errorMessage;

  factory GitHubPullRequestStatus.fromJson(Map<String, dynamic> json) {
    final ref = json['ref'] as Map<String, dynamic>?;
    final err = json['error'] as Map<String, dynamic>?;
    return GitHubPullRequestStatus(
      host: (ref?['host'] ?? json['host'] ?? 'github.com').toString(),
      owner: (ref?['owner'] ?? json['owner'] ?? '').toString(),
      repo: (ref?['repo'] ?? json['repo'] ?? '').toString(),
      number:
          ((ref?['number'] ?? json['number'] ?? json['prNumber']) as num?)
              ?.toInt() ??
          0,
      url: (json['url'] ?? '').toString(),
      title: (json['title'] ?? '').toString(),
      state: (json['state'] ?? '').toString(),
      reviewState:
          (json['reviewState'] ?? json['review_state'] ?? '').toString(),
      draft: json['draft'] == true || json['isDraft'] == true,
      merged: json['merged'] == true || json['isMerged'] == true,
      errorMessage: (err?['message'] ?? '').toString(),
    );
  }
}

class ImportedProjectResult {
  const ImportedProjectResult({
    this.projectName = '',
    this.projectRootUri = '',
    this.shouldDownloadFirebaseSkill = false,
    this.latestConversationId = '',
  });

  final String projectName;
  final String projectRootUri;
  final bool shouldDownloadFirebaseSkill;
  final String latestConversationId;

  factory ImportedProjectResult.fromJson(Map<String, dynamic> json) =>
      ImportedProjectResult(
        projectName:
            (json['projectName'] ?? json['project_name'] ?? '').toString(),
        projectRootUri:
            (json['projectRootUri'] ?? json['project_root_uri'] ?? '')
                .toString(),
        shouldDownloadFirebaseSkill:
            json['shouldDownloadFirebaseSkill'] == true ||
            json['should_download_firebase_skill'] == true,
        latestConversationId:
            (json['latestConversationId'] ??
                    json['latest_conversation_id'] ??
                    '')
                .toString(),
      );
}

class WorkspaceEntry {
  const WorkspaceEntry({
    required this.uri,
    required this.name,
    required this.isDirectory,
  });

  final String uri;
  final String name;
  final bool isDirectory;

  factory WorkspaceEntry.fromJson(Map<String, dynamic> json) {
    final uri = json['uri']?.toString() ?? '';
    final ft = json['fileType']?.toString() ?? '';
    final isDir = ft.contains('DIRECTORY') || ft == '2';
    return WorkspaceEntry(
      uri: uri,
      name: shortFileName(uri),
      isDirectory: isDir,
    );
  }
}

class VcsChangeItem {
  const VcsChangeItem({
    required this.path,
    required this.status,
    this.staged = false,
    this.uri = '',
  });

  final String path;
  final String status;
  final bool staged;
  final String uri;

  String get targetPathOrUri => uri.isNotEmpty ? uri : path;

  factory VcsChangeItem.fromJson(Map<String, dynamic> json, {bool staged = false}) =>
      VcsChangeItem(
        path: json['path']?.toString() ??
            json['relativePath']?.toString() ??
            json['uri']?.toString() ??
            '',
        uri: json['uri']?.toString() ?? '',
        status: json['status']?.toString() ?? json['changeType']?.toString() ?? 'M',
        staged: staged,
      );
}

class VcsState {
  const VcsState({
    this.vcsType = '',
    this.currentRef = '',
    this.repoPath = '',
    this.commitsAhead = 0,
    this.commitsBehind = 0,
    this.stagedChanges = const [],
    this.workingChanges = const [],
    this.environmentState = '',
  });

  final String vcsType;
  final String currentRef;
  final String repoPath;
  final int commitsAhead;
  final int commitsBehind;
  final List<VcsChangeItem> stagedChanges;
  final List<VcsChangeItem> workingChanges;
  final String environmentState;

  bool get isEnvironmentStopped =>
      environmentState == 'ENVIRONMENT_STATE_STOPPED' ||
      environmentState == '1';

  factory VcsState.fromJson(Map<String, dynamic> json) {
    final st = (json['state'] as Map<String, dynamic>?) ?? json;
    final staged = (st['stagedChanges'] as List<dynamic>? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map((e) => VcsChangeItem.fromJson(e, staged: true))
        .toList();
    final working = (st['workingDirectoryChanges'] as List<dynamic>? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map((e) => VcsChangeItem.fromJson(e))
        .toList();
    return VcsState(
      vcsType: st['vcsType']?.toString() ?? '',
      currentRef: st['currentRef']?.toString() ?? '',
      repoPath: st['repoPath']?.toString() ?? '',
      commitsAhead: (st['commitsAhead'] as num?)?.toInt() ?? 0,
      commitsBehind: (st['commitsBehind'] as num?)?.toInt() ?? 0,
      stagedChanges: staged,
      workingChanges: working,
      environmentState: json['environmentState']?.toString() ?? '',
    );
  }
}

class LspPosition {
  const LspPosition({this.row = 0, this.col = 0});

  final int row;
  final int col;

  int get lineNumber => row + 1;

  factory LspPosition.fromJson(Map<String, dynamic> json) => LspPosition(
    row: ((json['row'] ?? json['line']) as num?)?.toInt() ?? 0,
    col: ((json['col'] ?? json['column'] ?? json['character']) as num?)
            ?.toInt() ??
        0,
  );
}

class LspRange {
  const LspRange({
    this.start = const LspPosition(),
    this.end = const LspPosition(),
  });

  final LspPosition start;
  final LspPosition end;

  factory LspRange.fromJson(Map<String, dynamic> json) {
    final rawStart =
        (json['startPosition'] ?? json['start']) as Map<String, dynamic>?;
    final rawEnd =
        (json['endPosition'] ?? json['end']) as Map<String, dynamic>?;
    return LspRange(
      start: rawStart != null
          ? LspPosition.fromJson(rawStart)
          : const LspPosition(),
      end: rawEnd != null ? LspPosition.fromJson(rawEnd) : const LspPosition(),
    );
  }
}

class LspLocation {
  const LspLocation({
    required this.uri,
    this.range,
    this.linePreview = '',
  });

  final String uri;
  final LspRange? range;
  final String linePreview;

  String get displayName => shortFileName(uri);
  int get lineNumber => (range?.start.row ?? 0) + 1;

  factory LspLocation.fromJson(Map<String, dynamic> json) {
    final rawRange = json['range'] as Map<String, dynamic>?;
    return LspLocation(
      uri: (json['uri'] ?? json['fileUri'] ?? '').toString(),
      range: rawRange != null ? LspRange.fromJson(rawRange) : null,
      linePreview:
          (json['linePreview'] ?? json['line_preview'] ?? '').toString(),
    );
  }
}

class LspReferencesResult {
  const LspReferencesResult({
    this.locations = const [],
    this.truncated = false,
  });

  final List<LspLocation> locations;
  final bool truncated;

  factory LspReferencesResult.fromJson(Map<String, dynamic> json) {
    final raw = json['locations'] as List<dynamic>? ?? const [];
    return LspReferencesResult(
      locations: List<LspLocation>.unmodifiable(
        raw
            .whereType<Map<String, dynamic>>()
            .map(LspLocation.fromJson)
            .where((l) => l.uri.isNotEmpty),
      ),
      truncated: json['truncated'] == true,
    );
  }
}

class LspHoverResult {
  const LspHoverResult({this.contents = '', this.range});

  final String contents;
  final LspRange? range;

  bool get isEmpty => contents.trim().isEmpty;

  factory LspHoverResult.fromJson(Map<String, dynamic> json) {
    final rawRange = json['range'] as Map<String, dynamic>?;
    return LspHoverResult(
      contents: (json['contents'] ?? '').toString(),
      range: rawRange != null ? LspRange.fromJson(rawRange) : null,
    );
  }
}

class RepoInfoItem {
  const RepoInfoItem({
    required this.repoUri,
    this.defaultBranch = '',
    this.currentBranch = '',
    this.branches = const [],
  });

  final String repoUri;
  final String defaultBranch;
  final String currentBranch;
  final List<String> branches;

  factory RepoInfoItem.fromJson(Map<String, dynamic> json) {
    final rawBranches = json['branches'] as List<dynamic>? ?? const [];
    final branches = <String>[];
    for (final b in rawBranches) {
      if (b is Map) {
        final name = (b['name'] ?? '').toString().trim();
        if (name.isNotEmpty) branches.add(name);
      } else if (b is String && b.trim().isNotEmpty) {
        branches.add(b.trim());
      }
    }
    final defaultBranch =
        (json['defaultBranch'] ?? json['default_branch'] ?? '')
            .toString()
            .trim();
    return RepoInfoItem(
      repoUri: (json['repoUri'] ?? json['uri'] ?? '').toString().trim(),
      defaultBranch: defaultBranch.isNotEmpty
          ? defaultBranch
          : (branches.contains('main')
                ? 'main'
                : (branches.contains('master') ? 'master' : '')),
      currentBranch:
          (json['currentBranch'] ?? json['current_branch'] ?? '')
              .toString()
              .trim(),
      branches: List<String>.unmodifiable(branches),
    );
  }
}

class WorkspaceTrustStatus {
  const WorkspaceTrustStatus({
    this.trusted = false,
    this.statusLabel = '',
    this.paths = const [],
  });

  final bool trusted;
  final String statusLabel;
  final List<String> paths;

  factory WorkspaceTrustStatus.fromJson(
    Map<String, dynamic> json, {
    bool fallbackTrusted = false,
    List<String> fallbackPaths = const [],
  }) {
    final statusRaw = json['status'];
    if (statusRaw is Map<String, dynamic>) {
      final isTrusted =
          statusRaw['trusted'] == true ||
          statusRaw['isTrusted'] == true ||
          (statusRaw['state']?.toString().toUpperCase().contains('TRUSTED') ??
              false);
      final rawPaths =
          (statusRaw['paths'] ?? statusRaw['trustedPaths']) as List<dynamic>? ??
          const [];
      return WorkspaceTrustStatus(
        trusted: statusRaw.containsKey('trusted') ||
                statusRaw.containsKey('isTrusted') ||
                statusRaw.containsKey('state')
            ? isTrusted
            : fallbackTrusted,
        statusLabel: (statusRaw['state'] ?? statusRaw['status'] ?? '')
            .toString()
            .trim(),
        paths: rawPaths.isNotEmpty
            ? List<String>.unmodifiable(rawPaths.map((e) => e.toString()))
            : List<String>.unmodifiable(fallbackPaths),
      );
    }
    final statusStr = statusRaw?.toString().trim() ?? '';
    final isTrusted = statusStr.isNotEmpty
        ? (statusStr.toUpperCase().contains('TRUSTED') &&
              !statusStr.toUpperCase().contains('UNTRUSTED'))
        : fallbackTrusted;
    return WorkspaceTrustStatus(
      trusted: isTrusted,
      statusLabel: statusStr,
      paths: List<String>.unmodifiable(fallbackPaths),
    );
  }
}
