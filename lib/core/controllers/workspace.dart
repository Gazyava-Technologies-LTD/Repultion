import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../models.dart';

import '../session.dart';

enum FilePreviewKind { text, markdown, notebook, image, binary }

const Set<String> _kImageExtensions = {
  '.png',
  '.jpg',
  '.jpeg',
  '.webp',
  '.gif',
  '.bmp',
};

const Set<String> _kBinaryExtensions = {
  '.pdf',
  '.docx',
  '.doc',
  '.xlsx',
  '.xls',
  '.pptx',
  '.ppt',
  '.zip',
  '.7z',
  '.rar',
  '.tar',
  '.gz',
  '.bz2',
  '.xz',
  '.exe',
  '.dll',
  '.so',
  '.dylib',
  '.msi',
  '.apk',
  '.ipa',
  '.mp4',
  '.mkv',
  '.avi',
  '.mov',
  '.webm',
  '.mp3',
  '.wav',
  '.flac',
  '.ogg',
  '.sqlite',
  '.db',
  '.pb',
  '.bin',
  '.wasm',
  '.ico',
  '.ttf',
  '.otf',
  '.woff',
  '.woff2',
};

class WorkspaceController {
  WorkspaceController({required this._session});

  final ServerSession _session;

  List<String> trackedWorkspaces = const [];

  String? currentDirUri;

  List<WorkspaceEntry> dirEntries = const [];

  int directoryRequest = 0;

  int workspaceGeneration = 0;

  final gitRoots = <String, String>{};

  String? vcsStreamId;

  String? vcsWorkspaceUri;

  String? openedFileUri;

  String openedFileContent = '';

  List<int>? openedFileBase;

  String? openedFileTarget;

  bool openedFileRemote = false;

  final fileEdits =
      <
        String,
        ({
          int revision,
          String text,
          List<int>? base,
          String? target,
          bool remote,
        })
      >{};

  final fileConflicts =
      <String, ({List<int>? disk, String target, bool remote})>{};

  static const maxTextPreviewBytes = 2 * 1024 * 1024;

  static const maxImagePreviewBytes = 16 * 1024 * 1024;

  final savingFiles = <String>{};

  final savingTargets = <String>{};

  bool gitWorkingTreeBusy = false;

  int gitWorkingTreeOp = 0;

  int currentWorkingTreeRevision = 0;

  int fileRevision = 0;

  int openRequest = 0;

  String? lastOpenKey;

  FilePreviewKind openedFileKind = FilePreviewKind.text;

  int? openedFileSizeBytes;

  int? openedFileHighlightStart;

  int? openedFileHighlightEnd;

  final List<String> fileNavHistory = [];

  int fileNavIndex = -1;

  List<String> searchResults = const [];

  int fileSearchRequestId = 0;

  VcsState vcsState = const VcsState();

  bool isFileDirty(String uri) => fileEdits.containsKey(fileKey(uri));

  static String fileKey(String uri) {
    final path = p.normalize(p.absolute(fileUriToPath(uri)));
    return Platform.isWindows ? path.toLowerCase() : path;
  }

  static FilePreviewKind classifyFilePreviewKind(String pathOrUri) {
    final lower = pathOrUri.toLowerCase();
    final ext = p.extension(lower);
    if (_kImageExtensions.contains(ext)) return FilePreviewKind.image;
    if (ext == '.md' || ext == '.markdown' || ext == '.mdx') {
      return FilePreviewKind.markdown;
    }
    if (ext == '.ipynb') return FilePreviewKind.notebook;
    if (_kBinaryExtensions.contains(ext)) return FilePreviewKind.binary;
    return FilePreviewKind.text;
  }

  /// Heuristic binary detector matching git/VS Code: any NUL byte or
  /// excessive non-whitespace control bytes in the prefix indicates binary.
  static bool isLikelyBinaryBytes(List<int> sample) {
    if (sample.isEmpty) return false;
    var suspicious = 0;
    final len = sample.length > 4096 ? 4096 : sample.length;
    for (var i = 0; i < len; i++) {
      final b = sample[i];
      if (b == 0) return true;
      if (b < 7 || (b > 14 && b < 32 && b != 27)) {
        suspicious++;
      }
    }
    return suspicious / len > 0.15;
  }

  static Future<List<int>?> readWorkingFile(
    File file, {
    int limit = maxTextPreviewBytes,
  }) async {
    final type = await FileSystemEntity.type(file.path);
    if (type == FileSystemEntityType.notFound) return null;
    if (type != FileSystemEntityType.file) {
      throw FileSystemException('Expected a regular file', file.path);
    }
    final input = await file.open();
    try {
      final length = await input.length();
      if (length <= limit) {
        final bytes = await input.read(length + 1);
        if (bytes.length <= length) return bytes;
        throw FileSystemException(
          'File grew while it was being read',
          file.path,
        );
      }
      throw FileSystemException(
        'File exceeds the $limit byte limit',
        file.path,
      );
    } finally {
      await input.close();
    }
  }

  static Future<String> fileTargetKey(String path) async {
    final file = File(path);
    try {
      return fileKey(await file.resolveSymbolicLinks());
    } on FileSystemException {
      try {
        return fileKey(
          p.join(await file.parent.resolveSymbolicLinks(), p.basename(path)),
        );
      } on FileSystemException {
        return fileKey(path);
      }
    }
  }

  bool isCurrentVcsSnapshot(VcsState snapshot) =>
      !_session.disposed &&
      identical(snapshot, vcsState) &&
      vcsWorkspaceUri != null &&
      vcsWorkspaceUri == _session.settings.activeWorkspaceUri;
}
