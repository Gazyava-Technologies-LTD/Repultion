import 'dart:io';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../../core/models.dart' show boundedImageCachePxForDpr;
import '../../l10n/strings.dart';
import '../design/design.dart';

/// Borderless image lightbox dialog that frames the image cleanly against the
/// dimmed barrier without adding an oversized rectangular backdrop behind
/// tall/portrait screenshots.
Future<void> showImageLightboxDialog(
  BuildContext context, {
  required String title,
  Uint8List? bytes,
  File? file,
}) async {
  if ((bytes == null && file == null) || !context.mounted) return;
  await showDialog<void>(
    context: context,
    barrierColor: Colors.black.withValues(alpha: 0.84),
    animationStyle: MediaQuery.disableAnimationsOf(context)
        ? AnimationStyle.noAnimation
        : null,
    builder: (dialogCtx) {
      final scheme = Theme.of(dialogCtx).colorScheme;
      final cacheWidth = boundedImageCachePxForDpr(
        2560,
        MediaQuery.devicePixelRatioOf(dialogCtx),
        maxPx: 4096,
      );

      Widget errorPlaceholder() => Material(
        color: scheme.surfaceContainerLow,
        borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Symbols.broken_image_rounded,
                size: 32,
                color: scheme.onSurfaceVariant,
              ),
              const SizedBox(height: 8),
              Text(
                dialogCtx.tr('Could not decode image preview'),
                style: Theme.of(dialogCtx).textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      );

      final Widget imageWidget = bytes != null
          ? Image.memory(
              bytes,
              fit: BoxFit.contain,
              filterQuality: FilterQuality.medium,
              cacheWidth: cacheWidth,
              errorBuilder: (_, _, _) => errorPlaceholder(),
            )
          : Image.file(
              file!,
              fit: BoxFit.contain,
              filterQuality: FilterQuality.medium,
              cacheWidth: cacheWidth,
              errorBuilder: (_, _, _) => errorPlaceholder(),
            );

      return Dialog(
        backgroundColor: Colors.transparent,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        shadowColor: Colors.transparent,
        insetPadding: const EdgeInsets.all(24),
        child: GestureDetector(
          behavior: HitTestBehavior.translucent,
          onTap: () => Navigator.of(dialogCtx).pop(),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 1120, maxHeight: 820),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                GestureDetector(
                  onTap: () {},
                  child: Material(
                    color: scheme.surfaceContainerHigh.withValues(alpha: 0.94),
                    borderRadius: ExpressiveShape.radius(ExpressiveShape.full),
                    clipBehavior: Clip.antiAlias,
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(14, 4, 4, 4),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Symbols.image_rounded,
                            size: 16,
                            color: scheme.primary,
                          ),
                          const SizedBox(width: 8),
                          Flexible(
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 420),
                              child: Text(
                                title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(dialogCtx).textTheme.labelLarge
                                    ?.copyWith(fontWeight: FontWeight.w600),
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          IconButton(
                            tooltip: dialogCtx.tr('Close'),
                            visualDensity: VisualDensity.compact,
                            onPressed: () => Navigator.of(dialogCtx).pop(),
                            icon: const Icon(Symbols.close_rounded, size: 18),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Flexible(
                  child: GestureDetector(
                    onTap: () {},
                    child: InteractiveViewer(
                      minScale: 0.5,
                      maxScale: 6.0,
                      clipBehavior: Clip.none,
                      child: ClipRRect(
                        borderRadius: ExpressiveShape.radius(
                          ExpressiveShape.medium,
                        ),
                        child: imageWidget,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    },
  );
}
