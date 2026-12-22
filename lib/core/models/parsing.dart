import 'dart:convert';

DateTime? parseTimestamp(Object? value) {
  if (value == null) return null;
  if (value is String && value.isNotEmpty) {
    return DateTime.tryParse(value);
  }
  if (value is Map<String, dynamic>) {
    final secs = int.tryParse(value['seconds']?.toString() ?? '');
    if (secs != null) {
      return DateTime.fromMillisecondsSinceEpoch(secs * 1000, isUtc: true);
    }
  }
  return null;
}

/// Decodes percent-encoded URI segments while preserving literal `%` sequences
/// (e.g. `/tmp/100%done/a.dart`) and falling back to [raw] on invalid input.
String safeDecodeUri(String raw) {
  if (!raw.contains('%')) return raw;
  final escaped = raw.replaceAllMapped(
    RegExp(r'%(?![0-9A-Fa-f]{2})'),
    (_) => '%25',
  );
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

String decodeBase64Utf8(String b64) {
  try {
    return utf8.decode(base64Decode(b64), allowMalformed: true);
  } catch (_) {
    return b64;
  }
}

String pathToFileUri(String fsPath) {
  if (fsPath.startsWith('file://')) return fsPath;
  return Uri.file(fsPath).toString();
}

String fileUriToPath(String uri) {
  if (!uri.startsWith('file://')) return uri;
  try {
    return Uri.parse(uri).toFilePath();
  } catch (_) {
    return uri;
  }
}
