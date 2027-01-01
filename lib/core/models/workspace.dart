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
