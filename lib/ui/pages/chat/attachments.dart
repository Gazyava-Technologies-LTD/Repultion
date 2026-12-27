import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../../l10n/strings.dart';
import '../../../core/diag_reporter.dart';
import '../../../core/models.dart';
import '../../widgets/file_icon.dart';

const int kMaxAttachmentBytes = 15 * 1024 * 1024;
const int kMaxTotalAttachmentBytes = 30 * 1024 * 1024;

@visibleForTesting
SendPort? debugLastEncodeControlPort;

int estimateBase64DecodedBytes(String b64) {
  final len = b64.length;
  if (len == 0) return 0;
  var padding = 0;
  if (b64.endsWith('==')) {
    padding = 2;
  } else if (b64.endsWith('=')) {
    padding = 1;
  }
  final est = (len * 3) ~/ 4 - padding;
  return est < 0 ? 0 : est;
}

Future<String> encodeAttachmentBase64(Uint8List bytes) async {
  var captureControlPort = false;
  assert(() {
    captureControlPort = true;
    return true;
  }());
  final res = await Isolate.run(
    () => (
      encoded: base64Encode(bytes),
      controlPort: captureControlPort ? Isolate.current.controlPort : null,
    ),
  );
  assert(() {
    debugLastEncodeControlPort = res.controlPort;
    return true;
  }());
  return res.encoded;
}

String _attachmentPathKey(String path) {
  final normalized = p.normalize(p.absolute(path));
  return Platform.isWindows ? normalized.toLowerCase() : normalized;
}

String _guessAttachmentMime(String path) {
  final ext = p.extension(path).toLowerCase();
  return switch (ext) {
    '.png' => 'image/png',
    '.jpg' || '.jpeg' => 'image/jpeg',
    '.webp' => 'image/webp',
    '.gif' => 'image/gif',
    '.bmp' => 'image/bmp',
    '.svg' => 'image/svg+xml',
    '.heic' || '.heif' => 'image/heic',
    '.pdf' => 'application/pdf',
    '.json' => 'application/json',
    '.md' || '.markdown' => 'text/markdown',
    '.txt' || '.log' => 'text/plain',
    '.csv' => 'text/csv',
    '.html' || '.htm' => 'text/html',
    '.css' => 'text/css',
    '.xml' => 'application/xml',
    '.yaml' || '.yml' => 'application/yaml',
    '.toml' => 'application/toml',
    '.js' || '.mjs' => 'text/javascript',
    '.ts' ||
        '.tsx' ||
        '.jsx' ||
        '.dart' ||
        '.py' ||
        '.rs' ||
        '.go' ||
        '.c' ||
        '.cc' ||
        '.cpp' ||
        '.h' ||
        '.hpp' ||
        '.java' ||
        '.kt' ||
        '.sh' ||
        '.sql' => 'text/plain',
    _ => 'application/octet-stream',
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

Future<PendingAttachment?> pendingAttachmentFromBytesAsync({
  required String name,
  required Uint8List bytes,
  String? filePath,
  int maxBytes = kMaxAttachmentBytes,
}) async {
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
    base64Data: await encodeAttachmentBase64(bytes),
    filePath: filePath,
  );
}

typedef AttachmentReadResult = ({
  List<PendingAttachment> added,
  int skippedTooLarge,
  int skippedTotalLimit,
  int skippedDuplicate,
  int skippedUnreadable,
});

Future<AttachmentReadResult> readPendingAttachmentsDetailed(
  List<String> paths, {
  File Function(String path)? fileFactory,
  int maxBytes = kMaxAttachmentBytes,
  int maxTotalBytes = kMaxTotalAttachmentBytes,
  List<PendingAttachment> existing = const [],
}) async {
  final openFile = fileFactory ?? File.new;
  final added = <PendingAttachment>[];
  final seenPaths = <String>{
    for (final item in existing)
      if (item.filePath != null && item.filePath!.isNotEmpty)
        _attachmentPathKey(item.filePath!),
  };
  final seenData = <String>{
    for (final item in existing)
      if (item.base64Data.isNotEmpty) item.base64Data,
  };
  var totalBytes = 0;
  for (final item in existing) {
    totalBytes += estimateBase64DecodedBytes(item.base64Data);
  }
  var skippedTooLarge = 0;
  var skippedTotalLimit = 0;
  var skippedDuplicate = 0;
  var skippedUnreadable = 0;
  for (final rawPath in paths) {
    final trimmed = rawPath.trim();
    if (trimmed.isEmpty) continue;
    final path = fileUriToPath(trimmed);
    if (path.isEmpty) {
      skippedUnreadable++;
      continue;
    }
    final pathKey = _attachmentPathKey(path);
    if (seenPaths.contains(pathKey)) {
      skippedDuplicate++;
      continue;
    }
    try {
      final f = openFile(path);
      if (!await f.exists()) {
        skippedUnreadable++;
        continue;
      }
      final fileLength = await f.length();
      if (fileLength > maxBytes) {
        skippedTooLarge++;
        continue;
      }
      if (totalBytes + fileLength > maxTotalBytes) {
        skippedTotalLimit++;
        continue;
      }
      final bytes = await f.readAsBytes();
      if (bytes.length > maxBytes) {
        skippedTooLarge++;
        continue;
      }
      if (totalBytes + bytes.length > maxTotalBytes) {
        skippedTotalLimit++;
        continue;
      }
      final encoded = await encodeAttachmentBase64(bytes);
      if (!seenData.add(encoded)) {
        skippedDuplicate++;
        continue;
      }
      seenPaths.add(pathKey);
      totalBytes += bytes.length;
      added.add(PendingAttachment(
        name: p.basename(path),
        mimeType: _guessAttachmentMime(path),
        base64Data: encoded,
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
    skippedTotalLimit: skippedTotalLimit,
    skippedDuplicate: skippedDuplicate,
    skippedUnreadable: skippedUnreadable,
  );
}

Future<List<PendingAttachment>> readPendingAttachmentsFromPaths(
  List<String> paths, {
  File Function(String path)? fileFactory,
  int maxBytes = kMaxAttachmentBytes,
  int maxTotalBytes = kMaxTotalAttachmentBytes,
  List<PendingAttachment> existing = const [],
}) async {
  final result = await readPendingAttachmentsDetailed(
    paths,
    fileFactory: fileFactory,
    maxBytes: maxBytes,
    maxTotalBytes: maxTotalBytes,
    existing: existing,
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

    return SizedBox.square(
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
                        final imgBytes = decodeAttachmentBase64Cached(att);
                        if (imgBytes == null) {
                          return Tooltip(
                            message: att.name,
                            child: Container(
                              color: scheme.surfaceContainerHigh,
                              child: Icon(
                                Icons.broken_image_outlined,
                                size: 18,
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          );
                        }
                        return Semantics(
                          button: true,
                          child: Tooltip(
                            message: context.tr('Preview {0}', [att.name]),
                            child: Stack(
                              fit: StackFit.expand,
                              children: [
                                Image.memory(
                                  imgBytes,
                                  fit: BoxFit.cover,
                                  cacheHeight: boundedImageCachePxForDpr(
                                    size - 4,
                                    MediaQuery.devicePixelRatioOf(context),
                                  ),
                                  gaplessPlayback: true,
                                  errorBuilder: (_, _, _) => Container(
                                    color: scheme.surfaceContainerHigh,
                                    child: Icon(
                                      Icons.broken_image_outlined,
                                      size: 18,
                                      color: scheme.onSurfaceVariant,
                                    ),
                                  ),
                                ),
                                Positioned.fill(
                                  child: Material(
                                    type: MaterialType.transparency,
                                    child: InkWell(
                                      onTap: () => onPreview(context, att),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                    )
                  : Tooltip(
                      message: att.name,
                      child: Container(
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
          ),
          Positioned(
            top: 0,
            right: 0,
            child: Semantics(
              button: true,
              child: Tooltip(
                message: context.tr('Remove {0}', [att.name]),
                child: Material(
                  color: scheme.surfaceContainerHighest,
                  shape: const CircleBorder(),
                  elevation: 2,
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: onRemove,
                    child: Padding(
                      padding: const EdgeInsets.all(4),
                      child: Icon(
                        Icons.close_rounded,
                        size: 12,
                        color: scheme.onSurface,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
