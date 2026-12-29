import '../../../l10n/strings.dart';
import '../../design/design.dart';

import 'package:material_ui/material_ui.dart';

import '../../theme.dart' show kCodeFontFamily;
import '../../widgets/agy_animated_size.dart';
import '../../widgets/code_syntax.dart';
import '../../widgets/file_icon.dart';

typedef TurnFileChange = ({
  String uri,
  String fileName,
  String dirPath,
  int added,
  int removed,
});

typedef TurnChanges = ({
  int files,
  int added,
  int removed,
  List<TurnFileChange> entries,
});

class TurnFilesChangedCard extends StatelessWidget {
  const TurnFilesChangedCard({
    super.key,
    required this.turnChanges,
    required this.expanded,
    required this.onToggle,
    required this.onReview,
    required this.onOpenFile,
  });

  final TurnChanges turnChanges;
  final bool expanded;
  final VoidCallback onToggle;
  final VoidCallback onReview;
  final ValueChanged<String> onOpenFile;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final duration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : ExpressiveMotion.durationFast;
    return Material(
      color: scheme.surfaceContainerLow,
      borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Semantics(
                  expanded: expanded,
                  child: InkWell(
                    onTap: onToggle,
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
                      child: Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            context.tr(turnChanges.files == 1 ? '{0} file changed' : '{0} files changed', [turnChanges.files]),
                            style: Theme.of(context).textTheme.labelMedium
                                ?.copyWith(
                                  color: scheme.onSurface,
                                  fontWeight: FontWeight.w500,
                                ),
                          ),
                          if (turnChanges.added > 0 ||
                              turnChanges.removed > 0) ...[
                            Text(
                              '+${turnChanges.added}',
                              style: Theme.of(context).textTheme.labelMedium
                                  ?.copyWith(
                                    fontFamily: kCodeFontFamily,
                                    fontWeight: FontWeight.w600,
                                    color: diffAddedForeground(
                                      scheme.brightness,
                                    ),
                                    fontFeatures: const [
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                            ),
                            Text(
                              '-${turnChanges.removed}',
                              style: Theme.of(context).textTheme.labelMedium
                                  ?.copyWith(
                                    fontFamily: kCodeFontFamily,
                                    fontWeight: FontWeight.w600,
                                    color: diffRemovedForeground(
                                      scheme.brightness,
                                    ),
                                    fontFeatures: const [
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                            ),
                          ],
                          AnimatedRotation(
                            turns: expanded ? 0.25 : 0.0,
                            duration: duration,
                            curve: ExpressiveMotion.emphasizedDecelerate,
                            child: Icon(
                              Symbols.keyboard_arrow_right_rounded,
                              size: 16,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: Material(
                  color: scheme.surfaceContainerHigh,
                  borderRadius: ExpressiveShape.radius(ExpressiveShape.small),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: onReview,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 5,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Symbols.difference_rounded,
                            size: 13,
                            color: scheme.onSurfaceVariant,
                          ),
                          const SizedBox(width: 5),
                          Text(
                            context.tr('Review'),
                            style: Theme.of(context).textTheme.labelSmall
                                ?.copyWith(
                                  color: scheme.onSurface,
                                  fontWeight: FontWeight.w600,
                                ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
          AgyAnimatedSize(
            duration: ExpressiveMotion.durationFast,
            curve: ExpressiveMotion.emphasizedDecelerate,
            alignment: Alignment.topCenter,
            child: (expanded && turnChanges.entries.isNotEmpty)
                ? Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Divider(
                        height: 1,
                        color: scheme.outlineVariant.withValues(alpha: 0.25),
                      ),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxHeight: 220),
                        child: ListView.builder(
                          shrinkWrap: true,
                          padding: const EdgeInsets.symmetric(vertical: 4),
                          itemCount: turnChanges.entries.length,
                          itemBuilder: (context, idx) {
                            final entry = turnChanges.entries[idx];
                            return _TurnChangedFileRow(
                              entry: entry,
                              onTap: () => onOpenFile(entry.uri),
                            );
                          },
                        ),
                      ),
                    ],
                  )
                : const SizedBox.shrink(),
          ),
        ],
      ),
    );
  }
}

class _TurnChangedFileRow extends StatelessWidget {
  const _TurnChangedFileRow({required this.entry, required this.onTap});

  final TurnFileChange entry;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
        child: Row(
          children: [
            AgyFileIcon(entry.fileName, size: 14),
            const SizedBox(width: 8),
            Expanded(
              child: Tooltip(
                message: entry.dirPath.isEmpty
                    ? entry.fileName
                    : '${entry.dirPath}/${entry.fileName}',
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      entry.fileName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.labelMedium?.copyWith(
                        color: scheme.onSurface,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    if (entry.dirPath.isNotEmpty)
                      Text(
                        entry.dirPath,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.labelSmall
                            ?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                  ],
                ),
              ),
            ),
            if (entry.added > 0 || entry.removed > 0) ...[
              const SizedBox(width: 8),
              Text(
                '+${entry.added}',
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  fontFamily: kCodeFontFamily,
                  fontWeight: FontWeight.w600,
                  color: diffAddedForeground(scheme.brightness),
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
              const SizedBox(width: 5),
              Text(
                '-${entry.removed}',
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  fontFamily: kCodeFontFamily,
                  fontWeight: FontWeight.w600,
                  color: diffRemovedForeground(scheme.brightness),
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
