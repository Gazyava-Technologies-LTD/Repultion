import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../../core/agy_controller.dart';
import '../../../core/diag_reporter.dart';
import '../../../core/models.dart';
import '../../theme.dart' show kCodeFontFamily;
import '../../widgets/code_syntax.dart';
import '../../widgets/markdown_view.dart';

class FilePreviews {
  FilePreviews(this.readController);

  final AgyController Function() readController;
  String? _notebookJson;
  List<dynamic> _notebookCells = const [];
  Object? _notebookError;

  void clear() {
    _notebookJson = null;
    _notebookCells = const [];
    _notebookError = null;
  }

  Future<void> _revealInFileManager(String fsPath) async {
    final cmd = buildRevealInFileManagerCommand(fsPath, isDirectory: false);
    if (cmd == null) return;
    try {
      await Process.start(cmd.executable, cmd.arguments);
    } catch (e) {
      reportCaughtError('REVEAL_FILE', e);
    }
  }

  Future<void> _openExternally(String fsPath) async {
    final cmd = buildExternalFileOpenCommand(fsPath);
    if (cmd == null) return;
    try {
      await Process.start(cmd.executable, cmd.arguments);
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
    int? sizeBytes,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final file = File(fsPath);
    final sizeLabel = _formatBytes(sizeBytes);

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
                child: Image.file(
                  file,
                  fit: BoxFit.contain,
                  cacheWidth: boundedImageCachePxForDpr(
                    1920,
                    MediaQuery.devicePixelRatioOf(context),
                    maxPx: 2560,
                  ),
                  errorBuilder: (_, _, _) => Text(
                    'Unable to load image.',
                    style: textTheme.bodySmall?.copyWith(color: scheme.error),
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
              TextButton.icon(
                onPressed: () => _revealInFileManager(fsPath),
                icon: const Icon(Icons.folder_open_outlined, size: 15),
                label: const Text('Reveal'),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                ),
              ),
              const SizedBox(width: 4),
              FilledButton.tonalIcon(
                onPressed: () => _openExternally(fsPath),
                icon: const Icon(Icons.open_in_new_rounded, size: 15),
                label: const Text('Open'),
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget buildBinaryFileCard(
    BuildContext context,
    String fsPath,
    int? sizeBytes,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final ext = p.extension(fsPath).toLowerCase();
    final icon = switch (ext) {
      '.pdf' => Icons.picture_as_pdf_outlined,
      '.zip' || '.7z' || '.rar' || '.tar' || '.gz' => Icons.folder_zip_outlined,
      '.mp4' ||
      '.mkv' ||
      '.avi' ||
      '.mov' ||
      '.webm' => Icons.video_file_outlined,
      '.mp3' || '.wav' || '.flac' || '.ogg' => Icons.audio_file_outlined,
      _ => Icons.insert_drive_file_outlined,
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
                '${ext.isNotEmpty ? ext.substring(1).toUpperCase() : 'Binary'} file'
                '${sizeLabel.isNotEmpty ? ' · $sizeLabel' : ''}',
                style: textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                'This file cannot be displayed in the text editor.',
                textAlign: TextAlign.center,
                style: textTheme.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 16),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                alignment: WrapAlignment.center,
                children: [
                  OutlinedButton.icon(
                    onPressed: () => _revealInFileManager(fsPath),
                    icon: const Icon(Icons.folder_open_outlined, size: 16),
                    label: const Text('Reveal in File Manager'),
                  ),
                  FilledButton.tonalIcon(
                    onPressed: () => _openExternally(fsPath),
                    icon: const Icon(Icons.open_in_new_rounded, size: 16),
                    label: const Text('Open Externally'),
                  ),
                ],
              ),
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
    if (lower.endsWith('.ipynb')) {
      return _buildNotebookPreview(context, content, codeFontSize);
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
        onOpenFile: readController().openFile,
        onAddToChat: (quote) {
          final fsPath = fileUriToPath(uri);
          final note = '@$fsPath\n> ${quote.replaceAll('\n', '\n> ')}\n';
          final added = readController().appendToChatDraft(note);
          if (added && context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text('Added selection comment to chat draft'),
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
                Icons.auto_awesome_outlined,
                size: 15,
                color: scheme.primary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Select any text to add review feedback, or proceed.',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.labelSmall
                      ?.copyWith(color: scheme.onSurfaceVariant),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: () => readController().sendMessage('Proceed'),
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 6,
                  ),
                ),
                child: const Text('Proceed'),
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
    double codeFontSize,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    if (_notebookJson != rawJson) {
      _notebookJson = rawJson;
      _notebookCells = const [];
      _notebookError = null;
      try {
        final decoded = jsonDecode(rawJson);
        _notebookCells =
            (decoded is Map<String, dynamic> ? decoded['cells'] : null)
                as List<dynamic>? ??
            const [];
      } catch (error) {
        _notebookError = error;
      }
    }
    final error = _notebookError;
    if (error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Text(
            'Could not parse notebook JSON: $error',
            style: textTheme.bodySmall?.copyWith(color: scheme.error),
          ),
        ),
      );
    }
    final cells = _notebookCells;
    if (cells.isEmpty) {
      return Center(
        child: Text(
          'Empty notebook.',
          style: textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
        ),
      );
    }
    return ListView.separated(
      padding: const EdgeInsets.all(12),
      itemCount: cells.length,
      separatorBuilder: (_, _) => const SizedBox(height: 10),
      itemBuilder: (context, idx) {
        final cell = cells[idx] is Map<String, dynamic>
            ? cells[idx] as Map<String, dynamic>
            : const <String, dynamic>{};
        return _NotebookCell(
          cell: cell,
          codeFontSize: codeFontSize,
          onOpenFile: readController().openFile,
        );
      },
    );
  }
}

class _NotebookCell extends StatelessWidget {
  const _NotebookCell({
    required this.cell,
    required this.codeFontSize,
    required this.onOpenFile,
  });

  final Map<String, dynamic> cell;
  final double codeFontSize;
  final ValueChanged<String> onOpenFile;

  static final RegExp _ansiRe = RegExp(
    r'\x1B\[[0-?]*[ -/]*[@-~]|\x1B\][^\x07]*\x07',
  );

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final type = cell['cell_type']?.toString() ?? 'code';
    final rawSrc = cell['source'];
    final src = rawSrc is List
        ? rawSrc.map((e) => e.toString()).join()
        : (rawSrc?.toString() ?? '');
    if (type == 'markdown') {
      return AgyMarkdownView(
        data: src,
        codeFontSize: codeFontSize,
        onOpenFile: onOpenFile,
      );
    }
    final execCount = cell['execution_count'];
    final outputs = cell['outputs'] as List<dynamic>? ?? const [];
    final outText = StringBuffer();
    final errText = StringBuffer();
    final outImages = <Uint8List>[];
    for (final o in outputs.whereType<Map<String, dynamic>>()) {
      if (o['output_type'] == 'error') {
        final ename = o['ename']?.toString() ?? 'Error';
        final evalue = o['evalue']?.toString() ?? '';
        errText.writeln('$ename: $evalue');
        final tb = o['traceback'] as List<dynamic>? ?? const [];
        for (final line in tb) {
          errText.writeln(line.toString().replaceAll(_ansiRe, ''));
        }
        continue;
      }
      final t = o['text'];
      if (t is List) {
        outText.write(t.map((e) => e.toString()).join());
      } else if (t is String) {
        outText.write(t);
      }
      final data = o['data'];
      if (data is Map) {
        final tp = data['text/plain'];
        if (tp != null) {
          outText.write(tp is List ? tp.join() : tp.toString());
        }
        final rawImg = data['image/png'] ?? data['image/jpeg'];
        if (rawImg != null) {
          final b64 = (rawImg is List ? rawImg.join() : rawImg.toString())
              .replaceAll(RegExp(r'\s+'), '');
          try {
            outImages.add(base64Decode(b64));
          } catch (e) {
            reportCaughtError('NOTEBOOK_IMAGE', e, null, 'DEBUG');
          }
        }
      }
    }
    return ExpressiveCard(
      color: scheme.surfaceContainerLow,
      corner: ExpressiveShape.medium,
      padding: const EdgeInsets.all(10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'In [${execCount ?? ' '}]',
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
                src.trimRight(),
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
          if (outText.isNotEmpty ||
              errText.isNotEmpty ||
              outImages.isNotEmpty) ...[
            Divider(
              height: 16,
              color: scheme.outlineVariant.withValues(alpha: 0.35),
            ),
            if (outText.isNotEmpty)
              SelectableText(
                outText.toString().trimRight(),
                style: TextStyle(
                  fontFamily: kCodeFontFamily,
                  fontSize: codeFontSize - 1,
                  color: scheme.onSurfaceVariant,
                  height: 1.35,
                ),
              ),
            if (errText.isNotEmpty)
              SelectableText(
                errText.toString().trimRight(),
                style: TextStyle(
                  fontFamily: kCodeFontFamily,
                  fontSize: codeFontSize - 1,
                  color: scheme.error,
                  height: 1.35,
                ),
              ),
            for (final bytes in outImages)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: Image.memory(
                    bytes,
                    fit: BoxFit.contain,
                    cacheWidth: boundedImageCachePxForDpr(
                      960,
                      MediaQuery.devicePixelRatioOf(context),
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
