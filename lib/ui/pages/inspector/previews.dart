import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import '../../../l10n/strings.dart';
import '../../design/design.dart';
import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../../core/agy_controller.dart';
import '../../../core/diag_reporter.dart';
import '../../../core/models.dart';
import '../../theme.dart' show kCodeFontFamily;
import '../../widgets/code_syntax.dart';
import '../../widgets/dialog_lifecycle.dart';
import '../../widgets/markdown_view.dart';

enum _ExternalOpenAction { cancel, reveal, run }

class FilePreviews {
  FilePreviews(this.readController);

  final AgyController Function() readController;

  void clear() {}

  Future<void> downloadRemoteFile(
    BuildContext context,
    String fileUri,
  ) async {
    final fsPath = fileUriToPath(fileUri);
    final baseName = fsPath
        .replaceAll('\\', '/')
        .split('/')
        .where((s) => s.isNotEmpty)
        .lastOrNull ?? 'download';
    final downloaded = await readController().readRemoteFileBytes(fileUri);
    if (!context.mounted) return;
    if (!downloaded.ok || downloaded.bytes == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            context.tr('Download failed: {0}', [downloaded.error ?? '']),
          ),
          duration: const Duration(seconds: 3),
        ),
      );
      return;
    }
    final bytes = downloaded.bytes!;
    Uri? saveUri;
    try {
      saveUri = await FilePicker.saveFile(
        dialogTitle: context.tr('Save file as'),
        fileName: baseName,
        bytes: bytes,
      );
    } catch (e) {
      reportCaughtError('REMOTE_DOWNLOAD_PICKER', e, null, 'DEBUG');
      return;
    }
    if (saveUri == null || !context.mounted) return;
    final outPath = saveUri.isScheme('file')
        ? fileUriToPath(saveUri.toString())
        : (saveUri.scheme.isEmpty && saveUri.path.isNotEmpty
              ? saveUri.toFilePath(windows: Platform.isWindows)
              : '');
    if (outPath.isNotEmpty) {
      try {
        await File(outPath).writeAsBytes(bytes, flush: true);
      } catch (e) {
        reportCaughtError('REMOTE_DOWNLOAD_WRITE', e, null, 'DEBUG');
        if (!context.mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(context.tr('Download failed: {0}', [e.toString()])),
            duration: const Duration(seconds: 3),
          ),
        );
        return;
      }
    }
    if (!context.mounted) return;
    final savedName = outPath.isNotEmpty ? p.basename(outPath) : baseName;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(context.tr('Saved {0}', [savedName])),
        duration: const Duration(seconds: 3),
      ),
    );
  }

  Future<void> _revealInFileManager(String fsPath) async {
    try {
      await revealPathInFileManager(fsPath, isDirectory: false);
    } catch (e) {
      reportCaughtError('REVEAL_FILE', e);
    }
  }

  Future<void> _openExternally(BuildContext context, String fsPath) async {
    if (isExecutableFilePath(fsPath)) {
      final fileName = p.basename(fsPath);
      final action = await showManagedDialog<_ExternalOpenAction>(
        context: context,
        builder: (dialogContext) {
          final scheme = Theme.of(dialogContext).colorScheme;
          return AlertDialog(
            scrollable: true,
            title: Text(dialogContext.tr('Open executable file?')),
            content: Text(
              dialogContext.tr('"{0}" is an executable file or script. Opening it externally may run arbitrary code on your computer.\n\n{1}', [fileName, fsPath]),
            ),
            actions: [
              TextButton(
                onPressed: () =>
                    Navigator.of(dialogContext).pop(_ExternalOpenAction.cancel),
                child: Text(dialogContext.tr('Cancel')),
              ),
              FilledButton.tonal(
                autofocus: true,
                onPressed: () =>
                    Navigator.of(dialogContext).pop(_ExternalOpenAction.reveal),
                child: Text(dialogContext.tr('Reveal in folder')),
              ),
              TextButton(
                autofocus: false,
                style: TextButton.styleFrom(foregroundColor: scheme.error),
                onPressed: () =>
                    Navigator.of(dialogContext).pop(_ExternalOpenAction.run),
                child: Text(dialogContext.tr('Run anyway')),
              ),
            ],
          );
        },
      );
      if (action == _ExternalOpenAction.reveal) {
        await _revealInFileManager(fsPath);
      }
      if (action != _ExternalOpenAction.run) {
        return;
      }
    }
    final cmd = buildExternalFileOpenCommand(fsPath);
    if (cmd == null) return;
    try {
      await startDetachedProcess(cmd.executable, cmd.arguments);
    } catch (e) {
      reportCaughtError('OPEN_EXTERNAL', e);
    }
  }

  String _formatBytes(int? bytes) {
    if (bytes == null) return '';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  }

  Widget buildImagePreview(
    BuildContext context,
    String fsPath,
    int? sizeBytes, {
    List<int>? bytes,
    bool isRemote = false,
    String? fileUri,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final file = File(fsPath);
    final hasMemoryBytes = bytes != null && bytes.isNotEmpty;
    final showLocalActions = !isRemote;
    final sizeLabel = _formatBytes(sizeBytes ?? bytes?.length);
    final cacheWidth = boundedImageCachePxForDpr(
      1920,
      MediaQuery.devicePixelRatioOf(context),
      maxPx: 2560,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: InteractiveViewer(
            minScale: 0.25,
            maxScale: 5.0,
            child: Center(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: hasMemoryBytes
                    ? Image.memory(
                        Uint8List.fromList(bytes),
                        fit: BoxFit.contain,
                        cacheWidth: cacheWidth,
                        errorBuilder: (_, _, _) => Text(
                          context.tr('Unable to load image.'),
                          style: textTheme.bodySmall?.copyWith(
                            color: scheme.error,
                          ),
                        ),
                      )
                    : Image.file(
                        file,
                        fit: BoxFit.contain,
                        cacheWidth: cacheWidth,
                        errorBuilder: (_, _, _) => Text(
                          context.tr('Unable to load image.'),
                          style: textTheme.bodySmall?.copyWith(
                            color: scheme.error,
                          ),
                        ),
                      ),
              ),
            ),
          ),
        ),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          color: scheme.surfaceContainerLow,
          child: Row(
            children: [
              Text(
                '${p.extension(fsPath).toUpperCase().replaceFirst('.', '')}'
                '${sizeLabel.isNotEmpty ? ' · $sizeLabel' : ''}',
                style: textTheme.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
              const Spacer(),
              if (showLocalActions) ...[
                TextButton.icon(
                  onPressed: () => _revealInFileManager(fsPath),
                  icon: const Icon(Symbols.folder_open_rounded, size: 15),
                  label: Text(context.tr('Reveal')),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                  ),
                ),
                const SizedBox(width: 4),
                FilledButton.tonalIcon(
                  onPressed: () => _openExternally(context, fsPath),
                  icon: const Icon(Symbols.open_in_new_rounded, size: 15),
                  label: Text(context.tr('Open')),
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                  ),
                ),
              ] else if (fileUri != null && fileUri.isNotEmpty) ...[
                FilledButton.tonalIcon(
                  onPressed: () => downloadRemoteFile(context, fileUri),
                  icon: const Icon(Symbols.download_rounded, size: 15),
                  label: Text(context.tr('Download')),
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget buildBinaryFileCard(
    BuildContext context,
    String fsPath,
    int? sizeBytes, {
    bool isRemote = false,
    String? fileUri,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final ext = p.extension(fsPath).toLowerCase();
    final icon = switch (ext) {
      '.pdf' => Symbols.picture_as_pdf_rounded,
      '.zip' || '.7z' || '.rar' || '.tar' || '.gz' => Symbols.folder_zip_rounded,
      '.mp4' ||
      '.mkv' ||
      '.avi' ||
      '.mov' ||
      '.webm' => Symbols.video_file_rounded,
      '.mp3' || '.wav' || '.flac' || '.ogg' => Symbols.audio_file_rounded,
      _ => Symbols.insert_drive_file_rounded,
    };
    final sizeLabel = _formatBytes(sizeBytes);

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: ExpressiveCard(
          color: scheme.surfaceContainerLow,
          corner: ExpressiveShape.large,
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 42, color: scheme.primary),
              const SizedBox(height: 12),
              Text(
                p.basename(fsPath),
                textAlign: TextAlign.center,
                style: textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                context.tr('{0} file{1}', [ext.isNotEmpty ? ext.substring(1).toUpperCase() : context.tr('Binary'), sizeLabel.isNotEmpty ? ' · $sizeLabel' : '']),
                style: textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                context.tr('This file cannot be displayed in the text editor.'),
                textAlign: TextAlign.center,
                style: textTheme.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
              if (!isRemote) ...[
                const SizedBox(height: 16),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  alignment: WrapAlignment.center,
                  children: [
                    OutlinedButton.icon(
                      onPressed: () => _revealInFileManager(fsPath),
                      icon: const Icon(Symbols.folder_open_rounded, size: 16),
                      label: Text(context.tr('Reveal in File Manager')),
                    ),
                    FilledButton.tonalIcon(
                      onPressed: () => _openExternally(context, fsPath),
                      icon: const Icon(Symbols.open_in_new_rounded, size: 16),
                      label: Text(context.tr('Open Externally')),
                    ),
                  ],
                ),
              ] else if (fileUri != null && fileUri.isNotEmpty) ...[
                const SizedBox(height: 16),
                FilledButton.tonalIcon(
                  onPressed: () => downloadRemoteFile(context, fileUri),
                  icon: const Icon(Symbols.download_rounded, size: 16),
                  label: Text(context.tr('Download')),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget buildRichFilePreview(
    BuildContext context,
    String uri,
    String content,
    double codeFontSize,
  ) {
    final lower = uri.toLowerCase();
    final ctrl = readController();
    final fsPath = fileUriToPath(uri);
    final baseDirectory = fsPath.isNotEmpty ? p.dirname(fsPath) : null;
    final wsUri = ctrl.settings.activeWorkspaceUri;
    final wsPath = (wsUri != null && wsUri.isNotEmpty)
        ? fileUriToPath(wsUri)
        : '';
    final workspaceRoot = wsPath.isNotEmpty ? wsPath : null;
    if (lower.endsWith('.ipynb')) {
      return _buildNotebookPreview(
        context,
        content,
        codeFontSize,
        baseDirectory: baseDirectory,
        workspaceRoot: workspaceRoot,
      );
    }
    final isArtifactDoc =
        lower.contains('/brain/') ||
        lower.contains('\\brain\\') ||
        lower.endsWith('implementation_plan.md') ||
        lower.endsWith('walkthrough.md');
    final scheme = Theme.of(context).colorScheme;
    final mdScroll = SingleChildScrollView(
      padding: const EdgeInsets.all(14),
      child: AgyMarkdownView(
        data: content,
        codeFontSize: codeFontSize,
        baseDirectory: baseDirectory,
        workspaceRoot: workspaceRoot,
        onOpenFile: ctrl.openFile,
        onAddToChat: (quote) {
          final note = '@$fsPath\n> ${quote.replaceAll('\n', '\n> ')}\n';
          final added = readController().appendToChatDraft(note);
          if (added && context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(context.tr('Added selection comment to chat draft')),
                duration: Duration(seconds: 2),
              ),
            );
          }
        },
      ),
    );
    if (!isArtifactDoc) return mdScroll;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(child: mdScroll),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            color: scheme.surfaceContainer,
            border: Border(
              top: BorderSide(
                color: scheme.outlineVariant.withValues(alpha: 0.3),
              ),
            ),
          ),
          child: Row(
            children: [
              Icon(
                Symbols.auto_awesome_rounded,
                size: 15,
                color: scheme.primary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  context.tr('Select any text to add review feedback, or proceed.'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.labelSmall
                      ?.copyWith(color: scheme.onSurfaceVariant),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: () => readController().sendMessage(context.tr('Proceed')),
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 6,
                  ),
                ),
                child: Text(context.tr('Proceed')),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildNotebookPreview(
    BuildContext context,
    String rawJson,
    double codeFontSize, {
    String? baseDirectory,
    String? workspaceRoot,
  }) => _NotebookPreviewBody(
    rawJson: rawJson,
    codeFontSize: codeFontSize,
    baseDirectory: baseDirectory,
    workspaceRoot: workspaceRoot,
    onOpenFile: readController().openFile,
  );
}

const int _kAsyncNotebookParseThreshold = 16 * 1024;
const int _kMaxNotebookImages = 32;
const int _kMaxNotebookImageBase64Chars = 6 * 1024 * 1024;
const int _kMaxNotebookTotalImageBytes = 32 * 1024 * 1024;

typedef _RawNotebookCell = ({
  String cellType,
  String source,
  Object? executionCount,
  String stdout,
  String stderr,
  List<Uint8List> imageBytes,
});

typedef _RawNotebookParseResult = ({
  List<_RawNotebookCell> cells,
  List<String> imageErrors,
});

_RawNotebookParseResult _parseNotebookRaw(String rawJson) {
  final decoded = jsonDecode(rawJson);
  final rawCells = decoded is Map ? decoded['cells'] : null;
  if (rawCells is! List) {
    return (cells: const <_RawNotebookCell>[], imageErrors: const <String>[]);
  }
  final cells = <_RawNotebookCell>[];
  const maxRecordedImageErrors = 8;
  final imageErrors = <String>[];
  var skippedOverLimit = 0;
  var suppressedErrors = 0;
  var totalImages = 0;
  var totalImageBytes = 0;
  final ansiRe = _ParsedNotebookCell._ansiRe;
  final whitespaceRe = _ParsedNotebookCell._whitespaceRe;

  void recordImageError(String message) {
    if (imageErrors.length < maxRecordedImageErrors) {
      imageErrors.add(message);
    } else {
      suppressedErrors++;
    }
  }

  for (final rawCell in rawCells) {
    final cell = rawCell is Map ? rawCell : const <Object?, Object?>{};
    final type = cell['cell_type']?.toString() ?? 'code';
    final rawSrc = cell['source'];
    final src = rawSrc is List
        ? rawSrc.map((e) => e.toString()).join()
        : (rawSrc?.toString() ?? '');
    if (type == 'markdown') {
      cells.add((
        cellType: type,
        source: src,
        executionCount: null,
        stdout: '',
        stderr: '',
        imageBytes: const [],
      ));
      continue;
    }
    final execCount = cell['execution_count'];
    final rawOutputs = cell['outputs'];
    final outputs = rawOutputs is List ? rawOutputs : const <Object?>[];
    final outText = StringBuffer();
    final errText = StringBuffer();
    final outImageBytes = <Uint8List>[];
    for (final o in outputs) {
      if (o is! Map) continue;
      if (o['output_type'] == 'error') {
        final ename = o['ename']?.toString() ?? 'Error';
        final evalue = o['evalue']?.toString() ?? '';
        errText.writeln('$ename: $evalue');
        final tb = o['traceback'];
        if (tb is List) {
          for (final line in tb) {
            errText.writeln(line.toString().replaceAll(ansiRe, ''));
          }
        } else if (tb != null) {
          errText.writeln(tb.toString().replaceAll(ansiRe, ''));
        }
        continue;
      }
      final t = o['text'];
      if (t is List) {
        outText.write(t.map((e) => e.toString()).join());
      } else if (t != null) {
        outText.write(t.toString());
      }
      final data = o['data'];
      if (data is Map) {
        final tp = data['text/plain'];
        if (tp != null) {
          outText.write(tp is List ? tp.join() : tp.toString());
        }
        final rawImg = data['image/png'] ?? data['image/jpeg'];
        if (rawImg != null) {
          if (totalImages >= _kMaxNotebookImages) {
            skippedOverLimit++;
            continue;
          }
          final joined = rawImg is List ? rawImg.join() : rawImg.toString();
          if (joined.length > _kMaxNotebookImageBase64Chars * 2) {
            recordImageError('Skipped image: encoded payload too large');
            continue;
          }
          final b64 = joined.replaceAll(whitespaceRe, '');
          if (b64.length > _kMaxNotebookImageBase64Chars) {
            recordImageError('Skipped image: base64 exceeds limit');
            continue;
          }
          try {
            final bytes = base64Decode(b64);
            if (bytes.isEmpty) continue;
            if (totalImageBytes + bytes.length > _kMaxNotebookTotalImageBytes) {
              recordImageError('Skipped image: total decoded budget exceeded');
              continue;
            }
            totalImages++;
            totalImageBytes += bytes.length;
            outImageBytes.add(bytes);
          } catch (e) {
            recordImageError(e.toString());
          }
        }
      }
    }
    cells.add((
      cellType: type,
      source: src,
      executionCount: execCount,
      stdout: outText.toString().trimRight(),
      stderr: errText.toString().trimRight(),
      imageBytes: outImageBytes,
    ));
  }
  if (skippedOverLimit > 0) {
    imageErrors.add(
      'Skipped $skippedOverLimit image(s): exceeds limit ($_kMaxNotebookImages)',
    );
  }
  if (suppressedErrors > 0) {
    imageErrors.add('Suppressed $suppressedErrors additional notebook image error(s)');
  }
  return (cells: cells, imageErrors: imageErrors);
}

List<_ParsedNotebookCell> _materializeNotebookCells(
  _RawNotebookParseResult parsed,
) {
  for (final err in parsed.imageErrors) {
    reportCaughtError('NOTEBOOK_IMAGE', err, null, 'DEBUG');
  }
  return [
    for (final c in parsed.cells)
      _ParsedNotebookCell(
        cellType: c.cellType,
        source: c.source,
        executionCount: c.executionCount,
        stdout: c.stdout,
        stderr: c.stderr,
        images: [for (final bytes in c.imageBytes) MemoryImage(bytes)],
      ),
  ];
}

Future<_RawNotebookParseResult> _parseNotebookInIsolate(String rawJson) =>
    Isolate.run(() => _parseNotebookRaw(rawJson));

class _NotebookPreviewBody extends StatefulWidget {
  const _NotebookPreviewBody({
    required this.rawJson,
    required this.codeFontSize,
    required this.onOpenFile,
    this.baseDirectory,
    this.workspaceRoot,
  });

  final String rawJson;
  final double codeFontSize;
  final ValueChanged<String> onOpenFile;
  final String? baseDirectory;
  final String? workspaceRoot;

  @override
  State<_NotebookPreviewBody> createState() => _NotebookPreviewBodyState();
}

class _NotebookPreviewBodyState extends State<_NotebookPreviewBody> {
  int _parseSeq = 0;
  bool _loading = false;
  List<_ParsedNotebookCell> _cells = const [];
  Object? _error;

  @override
  void initState() {
    super.initState();
    _parse(widget.rawJson);
  }

  @override
  void didUpdateWidget(covariant _NotebookPreviewBody oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.rawJson != widget.rawJson) {
      _parse(widget.rawJson);
    }
  }

  void _parse(String rawJson) {
    final seq = ++_parseSeq;
    _cells = const [];
    _error = null;
    if (rawJson.length < _kAsyncNotebookParseThreshold) {
      _loading = false;
      try {
        _cells = _materializeNotebookCells(_parseNotebookRaw(rawJson));
      } catch (error) {
        _error = error;
      }
      return;
    }
    _loading = true;
    unawaited(() async {
      try {
        final raw = await _parseNotebookInIsolate(rawJson);
        if (!mounted || seq != _parseSeq) return;
        setState(() {
          _loading = false;
          _cells = _materializeNotebookCells(raw);
        });
      } catch (error) {
        if (!mounted || seq != _parseSeq) return;
        setState(() {
          _loading = false;
          _error = error;
        });
      }
    }());
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    final error = _error;
    if (error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Text(
            context.tr('Could not parse notebook JSON: {0}', [error]),
            style: textTheme.bodySmall?.copyWith(color: scheme.error),
          ),
        ),
      );
    }
    final cells = _cells;
    if (cells.isEmpty) {
      return Center(
        child: Text(
          context.tr('Empty notebook.'),
          style: textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
        ),
      );
    }
    return ListView.separated(
      padding: const EdgeInsets.all(12),
      itemCount: cells.length,
      separatorBuilder: (_, _) => const SizedBox(height: 10),
      itemBuilder: (context, idx) => _NotebookCell(
        key: ValueKey(idx),
        parsed: cells[idx],
        codeFontSize: widget.codeFontSize,
        baseDirectory: widget.baseDirectory,
        workspaceRoot: widget.workspaceRoot,
        onOpenFile: widget.onOpenFile,
      ),
    );
  }
}

class _ParsedNotebookCell {
  const _ParsedNotebookCell({
    required this.cellType,
    required this.source,
    required this.executionCount,
    required this.stdout,
    required this.stderr,
    required this.images,
  });

  static final RegExp _ansiRe = RegExp(
    r'\x1B\[[0-?]*[ -/]*[@-~]|\x1B\][^\x07]*\x07',
  );
  static final RegExp _whitespaceRe = RegExp(r'\s+');

  final String cellType;
  final String source;
  final Object? executionCount;
  final String stdout;
  final String stderr;
  final List<MemoryImage> images;
}

class _NotebookCell extends StatefulWidget {
  const _NotebookCell({
    super.key,
    required this.parsed,
    required this.codeFontSize,
    required this.onOpenFile,
    this.baseDirectory,
    this.workspaceRoot,
  });

  final _ParsedNotebookCell parsed;
  final double codeFontSize;
  final ValueChanged<String> onOpenFile;
  final String? baseDirectory;
  final String? workspaceRoot;

  @override
  State<_NotebookCell> createState() => _NotebookCellState();
}

class _NotebookCellState extends State<_NotebookCell> {
  static const int _maxCollapsedOutputChars = 4000;
  static const int _maxCollapsedOutputLines = 120;

  bool _stdoutExpanded = false;
  bool _stderrExpanded = false;

  @override
  void didUpdateWidget(covariant _NotebookCell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.parsed, widget.parsed)) {
      _stdoutExpanded = false;
      _stderrExpanded = false;
    }
  }

  ({String text, bool truncated}) _sliceOutput(String raw, bool expanded) {
    if (expanded) return (text: raw, truncated: false);
    var cutoff = raw.length;
    if (cutoff > _maxCollapsedOutputChars) {
      cutoff = _maxCollapsedOutputChars;
    }
    var lines = 1;
    for (var i = 0; i < cutoff; i++) {
      if (raw.codeUnitAt(i) == 0x0A) {
        lines++;
        if (lines > _maxCollapsedOutputLines) {
          cutoff = i;
          break;
        }
      }
    }
    if (cutoff > 0 && cutoff < raw.length) {
      final prev = raw.codeUnitAt(cutoff - 1);
      final next = raw.codeUnitAt(cutoff);
      if (prev >= 0xD800 && prev <= 0xDBFF && next >= 0xDC00 && next <= 0xDFFF) {
        cutoff--;
      }
    }
    if (cutoff < raw.length) {
      return (text: '${raw.substring(0, cutoff)}…', truncated: true);
    }
    return (text: raw, truncated: false);
  }

  Widget _outputTextBlock(
    String raw, {
    required bool expanded,
    required VoidCallback onToggle,
    required TextStyle style,
  }) {
    final sliced = _sliceOutput(raw, expanded);
    final canCollapse =
        expanded && _sliceOutput(raw, false).truncated;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SelectableText(sliced.text, style: style),
        if (sliced.truncated || canCollapse)
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              onPressed: onToggle,
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              ),
              child: Text(expanded ? context.tr('Show less') : context.tr('Show more')),
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final cell = widget.parsed;
    final codeFontSize = widget.codeFontSize;
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    if (cell.cellType == 'markdown') {
      return AgyMarkdownView(
        data: cell.source,
        codeFontSize: codeFontSize,
        baseDirectory: widget.baseDirectory,
        workspaceRoot: widget.workspaceRoot,
        onOpenFile: widget.onOpenFile,
      );
    }
    final cacheWidth = boundedImageCachePxForDpr(
      960,
      MediaQuery.devicePixelRatioOf(context),
    );
    return ExpressiveCard(
      color: scheme.surfaceContainerLow,
      corner: ExpressiveShape.medium,
      padding: const EdgeInsets.all(10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'In [${cell.executionCount ?? ' '}]',
            style: textTheme.labelSmall?.copyWith(
              color: scheme.primary,
              fontFamily: kCodeFontFamily,
            ),
          ),
          const SizedBox(height: 4),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: SelectableText.rich(
              highlightCodeBlock(
                cell.source.trimRight(),
                brightness: Theme.of(context).brightness,
                language: 'python',
                baseStyle: TextStyle(
                  fontFamily: kCodeFontFamily,
                  fontSize: codeFontSize - 0.5,
                  height: 1.4,
                ),
              ),
            ),
          ),
          if (cell.stdout.isNotEmpty ||
              cell.stderr.isNotEmpty ||
              cell.images.isNotEmpty) ...[
            Divider(
              height: 16,
              color: scheme.outlineVariant.withValues(alpha: 0.35),
            ),
            if (cell.stdout.isNotEmpty)
              _outputTextBlock(
                cell.stdout,
                expanded: _stdoutExpanded,
                onToggle: () =>
                    setState(() => _stdoutExpanded = !_stdoutExpanded),
                style: TextStyle(
                  fontFamily: kCodeFontFamily,
                  fontSize: codeFontSize - 1,
                  color: scheme.onSurfaceVariant,
                  height: 1.35,
                ),
              ),
            if (cell.stderr.isNotEmpty)
              _outputTextBlock(
                cell.stderr,
                expanded: _stderrExpanded,
                onToggle: () =>
                    setState(() => _stderrExpanded = !_stderrExpanded),
                style: TextStyle(
                  fontFamily: kCodeFontFamily,
                  fontSize: codeFontSize - 1,
                  color: scheme.error,
                  height: 1.35,
                ),
              ),
            for (final provider in cell.images)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: Image(
                    image: ResizeImage.resizeIfNeeded(
                      cacheWidth,
                      null,
                      provider,
                    ),
                    fit: BoxFit.contain,
                    errorBuilder: (_, _, _) => Container(
                      padding: const EdgeInsets.all(10),
                      color: scheme.surfaceContainerHigh,
                      child: Row(
                        children: [
                          Icon(
                            Symbols.broken_image_rounded,
                            size: 16,
                            color: scheme.onSurfaceVariant,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              context.tr('Unable to decode notebook image.'),
                              style: textTheme.labelSmall?.copyWith(
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ],
      ),
    );
  }
}
