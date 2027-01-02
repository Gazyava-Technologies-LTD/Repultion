part of '../markdown_view.dart';

class _MermaidDiagramCard extends StatefulWidget {
  const _MermaidDiagramCard({
    required this.source,
    required this.codeFontSize,
  });

  final String source;
  final double codeFontSize;

  @override
  State<_MermaidDiagramCard> createState() => _MermaidDiagramCardState();
}

class _MermaidDiagramCardState extends State<_MermaidDiagramCard> {
  bool _showSource = false;
  late MermaidGraph _graph;

  @override
  void initState() {
    super.initState();
    _graph = parseMermaidDiagram(widget.source);
  }

  @override
  void didUpdateWidget(covariant _MermaidDiagramCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.source != widget.source) {
      _graph = parseMermaidDiagram(widget.source);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final graph = _graph;
    final canRenderVisual = graph.isRenderable;

    return Material(
      color: scheme.surfaceContainerLow,
      borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            color: scheme.surfaceContainer,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
            child: Row(
              children: [
                Icon(Symbols.account_tree_rounded, size: 14, color: scheme.primary),
                const SizedBox(width: 6),
                Text(
                  'mermaid',
                  style: textTheme.labelSmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                    fontFamily: kCodeFontFamily,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const Spacer(),
                if (canRenderVisual) ...[
                  TextButton(
                    onPressed: () => setState(() => _showSource = !_showSource),
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                    ),
                    child: Text(_showSource ? context.tr('Diagram') : context.tr('Source')),
                  ),
                  const SizedBox(width: 4),
                ],
                _QuietCopyButton(text: widget.source),
              ],
            ),
          ),
          if (_showSource || !canRenderVisual)
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.all(14),
              child: SelectableText(
                widget.source,
                style: TextStyle(
                  fontFamily: kCodeFontFamily,
                  fontSize: widget.codeFontSize,
                  height: 1.5,
                  color: scheme.onSurface,
                ),
              ),
            )
          else
            NativeMermaidCanvas(graph: graph, source: widget.source),
        ],
      ),
    );
  }
}

final RegExp _markdownUriSchemeRe = RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]*:');
final RegExp _markdownLineFragmentRe = RegExp(
  r'^L?\d+(?:-L?\d+)?$',
  caseSensitive: false,
);

/// Resolves a relative Markdown file target from [baseDirectory], strictly
/// bounded within [workspaceRoot] (when [baseDirectory] lies inside it) or
/// [baseDirectory] itself. Never reads the process CWD.
({String path, String bound})? resolveRelativeMarkdownPath(
  String raw, {
  required String baseDirectory,
  String? workspaceRoot,
}) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty ||
      !p.isAbsolute(baseDirectory) ||
      p.isRootRelative(baseDirectory) ||
      trimmed.startsWith('#') ||
      trimmed.startsWith('/') ||
      trimmed.startsWith(r'\') ||
      _markdownUriSchemeRe.hasMatch(trimmed)) {
    return null;
  }
  final hashIdx = trimmed.indexOf('#');
  final withoutHash = hashIdx >= 0 ? trimmed.substring(0, hashIdx) : trimmed;
  final queryIdx = withoutHash.indexOf('?');
  final pathPart = queryIdx >= 0
      ? withoutHash.substring(0, queryIdx)
      : withoutHash;
  final decoded = safeDecodeUri(pathPart);
  if (decoded.isEmpty ||
      decoded.contains('\x00') ||
      decoded.startsWith('/') ||
      decoded.startsWith(r'\') ||
      _markdownUriSchemeRe.hasMatch(decoded) ||
      fileUriToPath(decoded).isEmpty) {
    return null;
  }
  final baseNorm = p.normalize(baseDirectory);
  var bound = baseNorm;
  if (workspaceRoot != null &&
      workspaceRoot.isNotEmpty &&
      p.isAbsolute(workspaceRoot) &&
      !p.isRootRelative(workspaceRoot)) {
    final wsNorm = p.normalize(workspaceRoot);
    if (p.equals(wsNorm, baseNorm) || p.isWithin(wsNorm, baseNorm)) {
      bound = wsNorm;
    }
  }
  final normalizedRel = decoded.replaceAll('\\', '/');
  final candidate = p.normalize(p.join(baseNorm, normalizedRel));
  if (!p.isWithin(bound, candidate)) return null;
  return (path: candidate, bound: bound);
}

/// Resolves a Markdown image target (`file:///...`, absolute path, or relative
/// path when [baseDirectory] is supplied) to a local absolute filesystem path,
/// or returns `null` for unsupported or out-of-bounds targets.
String? resolveMarkdownImagePath(
  String raw, {
  String? baseDirectory,
  String? workspaceRoot,
}) {
  final cleaned = raw.replaceAll('"', '').trim();
  final path = fileUriToPath(cleaned);
  if (p.isAbsolute(path) && !p.isRootRelative(path)) return path;
  if (baseDirectory == null || baseDirectory.isEmpty) return null;
  return resolveRelativeMarkdownPath(
    cleaned,
    baseDirectory: baseDirectory,
    workspaceRoot: workspaceRoot,
  )?.path;
}

const int kMaxMarkdownLocalImageBytes = 15 * 1024 * 1024;

Future<File?> checkLocalImageFile(String target) =>
    _statLocalImageFile(fileUriToPath(target));

Future<bool> _isResolvedPathWithinBound(
  String targetPath,
  String bound, {
  String tag = 'MARKDOWN_LINK_RESOLVE',
}) async {
  try {
    final resolvedRoot = await Directory(bound).resolveSymbolicLinks();
    final resolvedFile = await File(targetPath).resolveSymbolicLinks();
    return p.isWithin(resolvedRoot, resolvedFile);
  } on FileSystemException catch (error, stack) {
    reportCaughtError(tag, error, stack, 'DEBUG');
    return false;
  }
}

Future<File?> _statLocalImageFile(
  String localPath, {
  String? allowedRoot,
}) async {
  if (!p.isAbsolute(localPath) || p.isRootRelative(localPath)) return null;
  try {
    final file = File(localPath);
    final stat = await file.stat();
    // On POSIX, the mode also distinguishes regular files from devices.
    const fileTypeMask = 0xf000;
    const regularFileType = 0x8000;
    if (stat.type != FileSystemEntityType.file ||
        (!Platform.isWindows && (stat.mode & fileTypeMask) != regularFileType) ||
        stat.size > kMaxMarkdownLocalImageBytes) {
      return null;
    }
    if (allowedRoot != null &&
        allowedRoot.isNotEmpty &&
        !await _isResolvedPathWithinBound(
          localPath,
          allowedRoot,
          tag: 'LOCAL_IMAGE_STAT',
        )) {
      return null;
    }
    return file;
  } on FileSystemException catch (error, stack) {
    reportCaughtError('LOCAL_IMAGE_STAT', error, stack, 'DEBUG');
    return null;
  }
}

class CheckedLocalImage extends StatefulWidget {
  const CheckedLocalImage({
    super.key,
    required this.path,
    required this.placeholder,
    required this.buildImage,
    this.allowedRoot,
  });

  /// A native path already checked by [fileUriToPath].
  final String path;
  final String? allowedRoot;
  final Widget placeholder;
  final Widget Function(File) buildImage;

  @override
  State<CheckedLocalImage> createState() => _CheckedLocalImageState();
}

class _CheckedLocalImageState extends State<CheckedLocalImage> {
  late Future<File?> _file;

  @override
  void initState() {
    super.initState();
    _file = _statLocalImageFile(widget.path, allowedRoot: widget.allowedRoot);
  }

  @override
  void didUpdateWidget(covariant CheckedLocalImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.path != widget.path ||
        oldWidget.allowedRoot != widget.allowedRoot) {
      _file = _statLocalImageFile(widget.path, allowedRoot: widget.allowedRoot);
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<File?>(
    future: _file,
    builder: (context, snapshot) {
      final file = snapshot.connectionState == ConnectionState.done
          ? snapshot.data
          : null;
      return file == null ? widget.placeholder : widget.buildImage(file);
    },
  );
}

class _CheckedLocalMarkdownImageCard extends StatefulWidget {
  const _CheckedLocalMarkdownImageCard({
    required this.path,
    required this.allowedRoot,
    required this.builder,
  });

  final String path;
  final String? allowedRoot;
  final Widget Function(BuildContext context, File? verifiedFile) builder;

  @override
  State<_CheckedLocalMarkdownImageCard> createState() =>
      _CheckedLocalMarkdownImageCardState();
}

class _CheckedLocalMarkdownImageCardState
    extends State<_CheckedLocalMarkdownImageCard> {
  late Future<File?> _file;

  @override
  void initState() {
    super.initState();
    _file = _statLocalImageFile(widget.path, allowedRoot: widget.allowedRoot);
  }

  @override
  void didUpdateWidget(covariant _CheckedLocalMarkdownImageCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.path != widget.path ||
        oldWidget.allowedRoot != widget.allowedRoot) {
      _file = _statLocalImageFile(widget.path, allowedRoot: widget.allowedRoot);
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<File?>(
    future: _file,
    builder: (context, snapshot) => widget.builder(
      context,
      snapshot.connectionState == ConnectionState.done ? snapshot.data : null,
    ),
  );
}

class _MarkdownImageCard extends StatelessWidget {
  const _MarkdownImageCard({
    required this.source,
    required this.alt,
    this.onOpenFile,
    this.baseDirectory,
    this.workspaceRoot,
    this.untrustedReadme = false,
    this.allowedImageBaseDir,
  });

  final String source;
  final String alt;
  final ValueChanged<String>? onOpenFile;
  final String? baseDirectory;
  final String? workspaceRoot;
  final bool untrustedReadme;
  final String? allowedImageBaseDir;

  @override
  Widget build(BuildContext context) {
    final uri = Uri.tryParse(source);
    final remoteUri =
        uri != null && (uri.isScheme('http') || uri.isScheme('https'))
        ? uri
        : null;
    String? localPath;
    String? allowedRoot;
    var openTarget = source;
    if (remoteUri == null) {
      final cleaned = source.replaceAll('"', '').trim();
      final directPath = fileUriToPath(cleaned);
      if (allowedImageBaseDir != null && allowedImageBaseDir!.isNotEmpty) {
        if (p.isAbsolute(directPath) && !p.isRootRelative(directPath)) {
          final normBase = p.normalize(allowedImageBaseDir!);
          final normPath = p.normalize(directPath);
          if (p.isAbsolute(normBase) &&
              !p.isRootRelative(normBase) &&
              p.isWithin(normBase, normPath)) {
            localPath = normPath;
            allowedRoot = normBase;
            openTarget = pathToFileUri(normPath);
          }
        } else {
          final resolved = resolveRelativeMarkdownPath(
            cleaned,
            baseDirectory: allowedImageBaseDir!,
          );
          if (resolved != null) {
            localPath = resolved.path;
            allowedRoot = resolved.bound;
            openTarget = pathToFileUri(resolved.path);
          }
        }
      } else if (untrustedReadme) {
        // Fail closed: disallow local images without allowedImageBaseDir.
      } else if (p.isAbsolute(directPath) && !p.isRootRelative(directPath)) {
        localPath = directPath;
      } else if (baseDirectory != null && baseDirectory!.isNotEmpty) {
        final resolved = resolveRelativeMarkdownPath(
          cleaned,
          baseDirectory: baseDirectory!,
          workspaceRoot: workspaceRoot,
        );
        if (resolved != null) {
          localPath = resolved.path;
          allowedRoot = resolved.bound;
          openTarget = pathToFileUri(resolved.path);
        }
      }
    }
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final label = alt.isNotEmpty ? alt : (remoteUri?.host ?? source);

    Widget buildImage(
      BuildContext context, {
      File? file,
      bool zoomable = false,
    }) {
      final cacheWidth = boundedImageCachePxForDpr(
        zoomable ? 1920 : 960,
        MediaQuery.devicePixelRatioOf(context),
        maxPx: zoomable ? 2560 : 1920,
      );
      if (remoteUri != null) {
        return Image(
          image: ResizeImage(CappedNetworkImage(remoteUri), width: cacheWidth),
          fit: BoxFit.contain,
          errorBuilder: (_, _, _) => _brokenPlaceholder(
            context,
            context.tr('Unable to load image from {0}', [remoteUri.host]),
          ),
        );
      }
      if (file != null) {
        return Image.file(
          file,
          fit: BoxFit.contain,
          cacheWidth: cacheWidth,
          errorBuilder: (_, _, _) => _brokenPlaceholder(context, file.path),
        );
      }
      return _brokenPlaceholder(context, localPath ?? source);
    }

    Widget guardPreview(WidgetBuilder builder) => remoteUri == null
        ? builder(context)
        : RemoteImageGate(uri: remoteUri, builder: builder);

    Future<void> openVerifiedFile() async {
      final opener = onOpenFile;
      if (opener == null || localPath == null) return;
      if (allowedRoot != null &&
          !await _isResolvedPathWithinBound(
            localPath,
            allowedRoot,
            tag: 'LOCAL_IMAGE_STAT',
          )) {
        return;
      }
      opener(openTarget);
    }

    Widget buildCard(BuildContext context, File? verifiedFile) {
      final canOpen =
          onOpenFile != null && localPath != null && verifiedFile != null;
      return Material(
        color: scheme.surfaceContainerLow,
        borderRadius: ExpressiveShape.radius(ExpressiveShape.medium),
        clipBehavior: Clip.antiAlias,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            guardPreview((context) => ChatImagePreview(
              label: label,
              onTap: (remoteUri != null || (localPath != null && verifiedFile != null))
                  ? () async {
                      final file = localPath == null
                          ? null
                          : await _statLocalImageFile(
                              localPath,
                              allowedRoot: allowedRoot,
                            );
                      if (remoteUri == null && file == null) return;
                      if (!context.mounted) return;
                      await showDialog<void>(
                        context: context,
                        animationStyle: MediaQuery.disableAnimationsOf(context)
                            ? AnimationStyle.noAnimation
                            : null,
                        builder: (dialogContext) => Dialog(
                          backgroundColor: scheme.surface,
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Flexible(
                                child: InteractiveViewer(
                                  minScale: 0.5,
                                  maxScale: 4.0,
                                  child: buildImage(
                                    dialogContext,
                                    file: file,
                                    zoomable: true,
                                  ),
                                ),
                              ),
                              Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 14,
                                  vertical: 8,
                                ),
                                child: Row(
                                  children: [
                                    Expanded(
                                      child: Text(
                                        label,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: textTheme.bodySmall,
                                      ),
                                    ),
                                    if (onOpenFile != null && localPath != null)
                                      TextButton(
                                        onPressed: () {
                                          Navigator.of(dialogContext).pop();
                                          unawaited(openVerifiedFile());
                                        },
                                        child: Text(dialogContext.tr('Open in Inspector')),
                                      ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    }
                  : null,
              image: ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 340),
                child: localPath == null
                    ? buildImage(context)
                    : (verifiedFile == null
                        ? _brokenPlaceholder(context, localPath)
                        : buildImage(context, file: verifiedFile)),
              ),
            )),
            if (alt.isNotEmpty || canOpen)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        alt.isNotEmpty ? alt : (localPath ?? source),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.labelSmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                    if (canOpen)
                      InkWell(
                        borderRadius: BorderRadius.circular(8),
                        onTap: () => unawaited(openVerifiedFile()),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          child: Text(
                            context.tr('Inspect'),
                            style: textTheme.labelSmall?.copyWith(
                              color: scheme.primary,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
          ],
        ),
      );
    }

    if (localPath == null) return buildCard(context, null);
    return _CheckedLocalMarkdownImageCard(
      path: localPath,
      allowedRoot: allowedRoot,
      builder: buildCard,
    );
  }

  Widget _brokenPlaceholder(BuildContext context, String label) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.all(14),
      child: Row(
        children: [
          Icon(Symbols.broken_image_rounded, size: 18, color: scheme.onSurfaceVariant),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
            ),
          ),
        ],
      ),
    );
  }
}

class ChatImagePreview extends StatelessWidget {
  const ChatImagePreview({
    super.key,
    required this.image,
    required this.label,
    required this.onTap,
  });

  final Widget image;
  final String label;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Semantics(
    button: onTap != null,
    label: label,
    child: Stack(
      fit: StackFit.passthrough,
      children: [
        image,
        if (onTap != null)
          Positioned.fill(
            child: Material(
              type: MaterialType.transparency,
              child: InkWell(onTap: onTap),
            ),
          ),
      ],
    ),
  );
}

