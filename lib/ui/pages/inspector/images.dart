import 'dart:async';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

import 'package:flutter/rendering.dart' show MatrixUtils, RenderAbstractViewport, RenderBox;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../../l10n/strings.dart';
import '../../../core/diag_reporter.dart';
import '../../../core/models.dart';
import '../../widgets/editor_tools.dart';

typedef _ReviewImageKey = ({String path, int mtimeMs, FileDiffItem revision});

class ReviewImageCache {
  static const _maxEntries = 16;
  static const _maxBytes = 8 * 1024 * 1024;
  final _entries = <_ReviewImageKey, Uint8List>{};

  static Future<Uint8List?> _readFileBytesCapped(File file, int maxBytes) async {
    Uint8List? singleChunk;
    BytesBuilder? builder;
    var total = 0;
    await for (final chunk in file.openRead()) {
      total += chunk.length;
      if (total > maxBytes) return null;
      if (builder == null && singleChunk == null && chunk is Uint8List) {
        singleChunk = chunk;
      } else {
        builder ??= BytesBuilder(copy: false);
        if (singleChunk != null) {
          builder.add(singleChunk);
          singleChunk = null;
        }
        builder.add(chunk);
      }
    }
    return builder?.takeBytes() ?? singleChunk;
  }
  int _bytes = 0;
  int generation = 0;

  void clear() {
    generation++;
    _entries.clear();
    _bytes = 0;
  }

  void _remove(_ReviewImageKey key) {
    _bytes -= _entries.remove(key)?.lengthInBytes ?? 0;
  }

  Future<Uint8List?> load(
    String path,
    FileDiffItem revision,
    bool Function() isCurrent,
  ) async {
    try {
      final file = File(path);
      final stat = await file.stat();
      if (!isCurrent()) return null;
      final key = (
        path: path,
        mtimeMs: stat.modified.millisecondsSinceEpoch,
        revision: revision,
      );
      final exists = stat.type == FileSystemEntityType.file;
      for (final stale
          in _entries.keys
              .where((entry) => entry.path == path && (!exists || entry != key))
              .toList()) {
        _remove(stale);
      }
      if (!exists) return null;
      final cached = _entries.remove(key);
      if (cached != null) {
        _entries[key] = cached;
        return cached;
      }

      if (stat.size <= 0 || stat.size > _maxBytes) {
        _remove(key);
        return null;
      }

      final bytes = await _readFileBytesCapped(file, _maxBytes);
      if (!isCurrent() || bytes == null || bytes.isEmpty) return null;
      if (bytes.lengthInBytes <= _maxBytes) {
        _remove(key);
        while (_entries.length >= _maxEntries ||
            _bytes + bytes.lengthInBytes > _maxBytes) {
          _remove(_entries.keys.first);
        }
        _entries[key] = bytes;
        _bytes += bytes.lengthInBytes;
      }
      return bytes;
    } on FileSystemException catch (e) {
      reportCaughtError('REVIEW_IMAGE', e, null, 'DEBUG');
      return null;
    }
  }
}

class ReviewImageCard extends StatefulWidget {
  const ReviewImageCard({
    super.key,
    required this.filePath,
    required this.revision,
    required this.cache,
    required this.generation,
    required this.displayDir,
    required this.onOpenFile,
    required this.onCollapse,
  });

  final String filePath;
  final FileDiffItem revision;
  final ReviewImageCache cache;
  final int generation;
  final String displayDir;
  final VoidCallback onOpenFile;
  final VoidCallback onCollapse;

  @override
  State<ReviewImageCard> createState() => _ReviewImageCardState();
}

class _ReviewImageCardState extends State<ReviewImageCard> {
  ScrollPosition? _position;
  bool _visibilityCheckScheduled = false;
  Object? _request;
  Uint8List? _bytes;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final position = Scrollable.maybeOf(context)?.position;
    if (position != _position) {
      _position?.removeListener(_scheduleVisibilityCheck);
      _position = position;
      _position?.addListener(_scheduleVisibilityCheck);
    }
    _scheduleVisibilityCheck();
  }

  @override
  void didUpdateWidget(covariant ReviewImageCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.revision != widget.revision ||
        oldWidget.cache != widget.cache ||
        oldWidget.generation != widget.generation) {
      _request = null;
      _bytes = null;
    }
    _scheduleVisibilityCheck();
  }

  @override
  void dispose() {
    _position?.removeListener(_scheduleVisibilityCheck);
    super.dispose();
  }

  void _scheduleVisibilityCheck() {
    if (_visibilityCheckScheduled) return;
    _visibilityCheckScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _visibilityCheckScheduled = false;
      if (mounted) _loadIfVisible();
    });
  }

  Future<void> _loadIfVisible() async {
    // Review's custom slivers mount their children even outside the viewport.
    final box = context.findRenderObject();
    final viewport = RenderAbstractViewport.maybeOf(box);
    final bounds = box is RenderBox && box.hasSize && viewport != null
        ? MatrixUtils.transformRect(
            box.getTransformTo(viewport),
            box.paintBounds,
          )
        : Rect.zero;
    if (!bounds.isFinite ||
        viewport == null ||
        !bounds.overlaps(viewport.paintBounds)) {
      _request = null;
      if (_bytes != null) setState(() => _bytes = null);
      return;
    }
    final cache = widget.cache;
    final generation = cache.generation;
    if (_request != null) return;
    final request = _request = Object();
    bool isCurrent() =>
        mounted &&
        identical(request, _request) &&
        generation == cache.generation;
    final bytes = await cache.load(widget.filePath, widget.revision, isCurrent);
    if (isCurrent()) {
      if (bytes != null) setState(() => _bytes = bytes);
    } else if (mounted && identical(request, _request)) {
      _request = null;
    }
  }

  @override
  Widget build(BuildContext context) => VisualImageDiffCard(
    filePath: widget.filePath,
    fileName: widget.revision.displayName,
    displayDir: widget.displayDir,
    afterBytes: _bytes,
    beforeUnavailable: true,
    afterLabel: context.tr('On disk'),
    onOpenFile: widget.onOpenFile,
    onCollapse: widget.onCollapse,
  );
}
