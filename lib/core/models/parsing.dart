import 'dart:io';

DateTime? parseTimestamp(Object? value) {
  if (value == null) return null;
  if (value is String && value.isNotEmpty) {
    return DateTime.tryParse(value);
  }
  if (value is Map) {
    final secs = int.tryParse(value['seconds']?.toString() ?? '');
    if (secs != null) {
      final nanos = int.tryParse(value['nanos']?.toString() ?? '') ?? 0;
      return DateTime.fromMillisecondsSinceEpoch(
        secs * 1000 + nanos ~/ 1000000,
        isUtc: true,
      );
    }
  }
  return null;
}

final _barePercentPattern = RegExp(r'%(?![0-9A-Fa-f]{2})');
final _pathSepPattern = RegExp(r'[/\\]');
final _deviceStemSepPattern = RegExp(r'[.:]');
final _windowsDrivePathPattern = RegExp(r'^/[a-zA-Z]:(?:$|/)');

/// Decodes percent-encoded URI segments while preserving literal `%` sequences
/// (e.g. `/tmp/100%done/a.dart`) and falling back to [raw] on invalid input.
String safeDecodeUri(String raw) {
  if (!raw.contains('%')) return raw;
  final escaped = raw.replaceAllMapped(_barePercentPattern, (_) => '%25');
  try {
    return Uri.decodeFull(escaped);
  } catch (_) {
    return raw;
  }
}

String shortFileName(String uri) {
  if (uri.isEmpty) return '';
  final decoded = safeDecodeUri(uri);
  final normalized = decoded.replaceAll('\\', '/');
  final parts = normalized.split('/').where((p) => p.isNotEmpty).toList();
  return parts.isEmpty ? uri : parts.last;
}

final _fileUriScheme = RegExp(r'^file://', caseSensitive: false);

String pathToFileUri(String fsPath) {
  if (_fileUriScheme.hasMatch(fsPath)) return fsPath;
  return Uri.file(fsPath).toString();
}

final _fileScheme = RegExp(r'^file:', caseSensitive: false);
final _rootedFileScheme = RegExp(
  r'^file:(?:///|//localhost/|/(?!/))',
  caseSensitive: false,
);
final _networkPathPrefix = RegExp(r'^[/\\]{2}');
final _windowsDeviceName = RegExp(
  r'^(?:aux|con|conin\$|conout\$|nul|prn|(?:com|lpt)[1-9¹²³])$',
  caseSensitive: false,
);

bool _hasNetworkPathPrefix(String path) =>
    _networkPathPrefix.hasMatch(path.trimLeft());

bool _hasUnsafePath(String path) =>
    _hasNetworkPathPrefix(path) || path.contains('\u0000');

bool _isWindowsDevicePath(String path) {
  for (final segment in path.split(_pathSepPattern)) {
    if (segment.isEmpty) continue;
    final stem = segment.split(_deviceStemSepPattern).first.trimRight();
    if (_windowsDeviceName.hasMatch(stem)) {
      return true;
    }
  }
  return false;
}

/// Strips a Windows extended-length (`\\?\` or `\\?\UNC\`) prefix from [path].
String stripWindowsVerbatimPrefix(String path) {
  if (path.startsWith(r'\\?\') && path.length > 4) {
    if (path.length >= 8 && path.substring(4, 8).toLowerCase() == r'unc\') {
      return r'\\' + path.substring(8);
    }
    return path.substring(4);
  }
  return path;
}

/// Returns true when [uri] is a local `file:` URI using a POSIX root path
/// rather than a Windows drive-letter path (for example remote SSH hosts).
bool isPosixFileUri(String uri) {
  final parsed = Uri.tryParse(uri);
  if (parsed == null || parsed.scheme.toLowerCase() != 'file') return false;
  if (parsed.authority.isNotEmpty && parsed.authority != 'localhost') {
    return false;
  }
  final decodedPath = safeDecodeUri(parsed.path);
  return decodedPath.startsWith('/') &&
      !_windowsDrivePathPattern.hasMatch(decodedPath);
}

/// Returns an empty string when the URI cannot be used as a local file path.
String fileUriToPath(String uri, {bool? windows}) {
  final useWindows = windows ?? Platform.isWindows;
  if (_hasUnsafePath(uri)) return '';
  if (!_fileScheme.hasMatch(uri)) {
    // A native path can contain literal escapes such as `%00`. Inspect a
    // decoded copy only for a network prefix and keep the original file name.
    if (_hasNetworkPathPrefix(safeDecodeUri(uri)) ||
        (useWindows && _isWindowsDevicePath(uri))) {
      return '';
    }
    return uri;
  }
  if (!_rootedFileScheme.hasMatch(uri)) {
    return '';
  }
  final parsed = Uri.tryParse(uri);
  if (parsed == null ||
      (parsed.authority.isNotEmpty && parsed.authority != 'localhost') ||
      !parsed.path.startsWith('/') ||
      _hasUnsafePath(safeDecodeUri(parsed.path))) {
    return '';
  }
  final localUri = parsed.host.isEmpty ? parsed : parsed.replace(host: '');
  try {
    final path = localUri.toFilePath(windows: useWindows);
    return _hasUnsafePath(path) || (useWindows && _isWindowsDevicePath(path))
        ? ''
        : path;
  } on UnsupportedError {
    return '';
  } on FormatException {
    return '';
  }
}
