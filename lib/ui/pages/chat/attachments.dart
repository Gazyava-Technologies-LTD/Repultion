import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../../core/diag_reporter.dart';
import '../../../core/models.dart';
import '../../widgets/file_icon.dart';

const int kMaxAttachmentBytes = 15 * 1024 * 1024;

String _guessAttachmentMime(String path) {
  final ext = p.extension(path).toLowerCase();
  return switch (ext) {
    '.png' => 'image/png',
    '.jpg' || '.jpeg' => 'image/jpeg',
    '.webp' => 'image/webp',
    '.gif' => 'image/gif',
    '.pdf' => 'application/pdf',
    '.json' => 'application/json',
    '.md' => 'text/markdown',
    _ => 'text/plain',
  };
}

String extensionForImageMime(String mimeType) {
  final base = mimeType.split(';').first.trim().toLowerCase();
  return switch (base) {
    'image/jpeg' || 'image/jpg' => '.jpg',
    'image/webp' => '.webp',
    'image/gif' => '.gif',
    _ => '.png',
  };
}

PendingAttachment? pendingAttachmentFromBytes({
  required String name,
  required Uint8List bytes,
  String? filePath,
  int maxBytes = kMaxAttachmentBytes,
}) {
  if (bytes.length > maxBytes) return null;
  final trimmedName = name.trim();
  final resolvedName = trimmedName.isNotEmpty
      ? trimmedName
      : (filePath != null && filePath.isNotEmpty
            ? p.basename(filePath)
            : 'attachment');
  return PendingAttachment(
    name: resolvedName,
    mimeType: _guessAttachmentMime(resolvedName),
    base64Data: base64Encode(bytes),
    filePath: filePath,
  );
}

typedef AttachmentReadResult = ({
  List<PendingAttachment> added,
  int skippedTooLarge,
  int skippedUnreadable,
});

Future<AttachmentReadResult> readPendingAttachmentsDetailed(
  List<String> paths, {
  File Function(String path)? fileFactory,
  int maxBytes = kMaxAttachmentBytes,
}) async {
  final openFile = fileFactory ?? File.new;
  final added = <PendingAttachment>[];
  var skippedTooLarge = 0;
  var skippedUnreadable = 0;
  for (final rawPath in paths) {
    final trimmed = rawPath.trim();
    if (trimmed.isEmpty) continue;
    final path = fileUriToPath(trimmed);
    if (path.isEmpty) {
      skippedUnreadable++;
      continue;
    }
    try {
      final f = openFile(path);
      if (!await f.exists()) {
        skippedUnreadable++;
        continue;
      }
      if (await f.length() > maxBytes) {
        skippedTooLarge++;
        continue;
      }
      final bytes = await f.readAsBytes();
      if (bytes.length > maxBytes) {
        skippedTooLarge++;
        continue;
      }
      added.add(PendingAttachment(
        name: p.basename(path),
        mimeType: _guessAttachmentMime(path),
        base64Data: base64Encode(bytes),
        filePath: path,
      ));
    } catch (e) {
      skippedUnreadable++;
      reportCaughtError('ATTACH_FILE', e);
    }
  }
  return (
    added: added,
    skippedTooLarge: skippedTooLarge,
    skippedUnreadable: skippedUnreadable,
  );
}

Future<List<PendingAttachment>> readPendingAttachmentsFromPaths(
  List<String> paths, {
  File Function(String path)? fileFactory,
  int maxBytes = kMaxAttachmentBytes,
}) async {
  final result = await readPendingAttachmentsDetailed(
    paths,
    fileFactory: fileFactory,
    maxBytes: maxBytes,
  );
  return result.added;
}

class ComposerAttachments extends StatelessWidget {
  const ComposerAttachments({
    super.key,
    required this.attachments,
    required this.onRemove,
    required this.onPreview,
  });

  final List<PendingAttachment> attachments;
  final ValueChanged<int> onRemove;
  final void Function(BuildContext, PendingAttachment) onPreview;

  @override
  Widget build(BuildContext context) {
    final labelScale = MediaQuery.textScalerOf(context).scale(9) / 9;
    final tileSize = 52.0 + 12 * (labelScale - 1).clamp(0.0, 1.5);
    return SizedBox(
      height: tileSize,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: attachments.length,
        separatorBuilder: (_, _) => const SizedBox(width: 8),
        itemBuilder: (context, i) => _attachmentThumbnail(
          context,
          attachments[i],
          tileSize,
          () => onRemove(i),
        ),
      ),
    );
  }

  Widget _attachmentThumbnail(
    BuildContext context,
    PendingAttachment att,
    double size,
    VoidCallback onRemove,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final ext = p.extension(att.name).replaceFirst('.', '').toUpperCase();

    return Tooltip(
      message: att.isImage ? '${att.name} (click to preview)' : att.name,
      child: SizedBox.square(
        dimension: size,
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            Positioned.fill(
              top: 4,
              right: 4,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(11),
                child: att.isImage
                    ? Builder(
                        builder: (context) {
                          final imgBytes = decodeBase64Cached(att.base64Data);
                          if (imgBytes == null) {
                            return Container(
                              color: scheme.surfaceContainerHigh,
                              child: Icon(
                                Icons.broken_image_outlined,
                                size: 18,
                                color: scheme.onSurfaceVariant,
                              ),
                            );
                          }
                          return MouseRegion(
                            cursor: SystemMouseCursors.click,
                            child: GestureDetector(
                              onTap: () => onPreview(context, att),
                              child: Image.memory(
                                imgBytes,
                                fit: BoxFit.cover,
                                cacheHeight: boundedImageCachePxForDpr(
                                  size - 4,
                                  MediaQuery.devicePixelRatioOf(context),
                                ),
                                gaplessPlayback: true,
                              ),
                            ),
                          );
                        },
                      )
                    : Container(
                        color: scheme.surfaceContainerHigh,
                        padding: const EdgeInsets.all(4),
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            AgyFileIcon(att.name, size: 16),
                            if (ext.isNotEmpty)
                              Flexible(
                                child: Text(
                                  ext.length > 4 ? ext.substring(0, 4) : ext,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: Theme.of(context).textTheme.labelSmall
                                      ?.copyWith(
                                        fontSize: 9,
                                        fontWeight: FontWeight.w700,
                                        color: scheme.onSurfaceVariant,
                                      ),
                                ),
                              ),
                          ],
                        ),
                      ),
              ),
            ),
            Positioned(
              top: 0,
              right: 0,
              child: Material(
                color: scheme.surfaceContainerHighest,
                shape: const CircleBorder(),
                elevation: 2,
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: onRemove,
                  child: Padding(
                    padding: const EdgeInsets.all(2.5),
                    child: Icon(
                      Icons.close_rounded,
                      size: 11,
                      color: scheme.onSurface,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
