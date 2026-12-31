import 'dart:convert';

import '../diag_reporter.dart';

/// Host allowlist for Google account verification URLs (matching Antigravity 2.0
/// `Fed` in `ref_ui/main.js`).
const Set<String> kVerificationAllowedHosts = {
  'accounts.google.com',
  'myaccount.google.com',
};

/// Host allowlist for "Learn more" links on verification prompts (matching
/// Antigravity 2.0 `Ged` in `ref_ui/main.js`).
const Set<String> kVerificationLearnMoreAllowedHosts = {
  'support.google.com',
};

final RegExp _kValidUriCharsRe = RegExp(
  r"^[A-Za-z0-9\-._~:/?#@!$&'()*+,;=%]+$",
);
final RegExp _kInvalidPercentEscapeRe = RegExp(r'%(?![0-9A-Fa-f]{2})');
final RegExp _kValidationUrlPairRe = RegExp(
  r'"?validation_url"?\s*[:=]\s*"?(https://[^\s",}\]]+)"?',
  caseSensitive: false,
);
final RegExp _kLearnMoreUrlPairRe = RegExp(
  r'"?validation_learn_more_url"?\s*[:=]\s*"?(https://[^\s",}\]]+)"?',
  caseSensitive: false,
);

/// Structured account-verification prompt extracted from a `VALIDATION_REQUIRED`
/// backend error (`google.rpc.ErrorInfo` with `metadata.validation_url`),
/// matching Antigravity 2.0's `vYd` / `xYd` / `Led` flow.
class AccountVerificationInfo {
  const AccountVerificationInfo({
    required this.validationUrl,
    this.learnMoreUrl,
  });

  final String validationUrl;
  final String? learnMoreUrl;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AccountVerificationInfo &&
          other.validationUrl == validationUrl &&
          other.learnMoreUrl == learnMoreUrl;

  @override
  int get hashCode => Object.hash(validationUrl, learnMoreUrl);
}

/// Validates and normalizes an HTTPS URL against [allowedHosts], mirroring
/// Antigravity 2.0's `Hed(url, allowedHosts)` check.
String? sanitizeVerificationUrl(
  String? raw, {
  required Set<String> allowedHosts,
}) {
  if (raw == null) return null;
  final trimmed = raw.trim();
  if (trimmed.isEmpty || trimmed.length > 8192) return null;
  if (!_kValidUriCharsRe.hasMatch(trimmed)) return null;
  if (!trimmed.toLowerCase().startsWith('https://')) return null;

  final rest = trimmed.substring(8);
  final sepIdx = rest.indexOf(RegExp(r'[/?#]'));
  final host = (sepIdx == -1 ? rest : rest.substring(0, sepIdx)).toLowerCase();
  final tail = sepIdx == -1 ? '' : rest.substring(sepIdx);
  if (!allowedHosts.contains(host)) return null;
  if (_kInvalidPercentEscapeRe.hasMatch(tail)) return null;
  if (tail.indexOf('#') != tail.lastIndexOf('#')) return null;

  if (tail.startsWith('/')) {
    final pathEnd = tail.indexOf(RegExp(r'[?#]'));
    final path = pathEnd == -1 ? tail : tail.substring(0, pathEnd);
    if (path.contains('%') ||
        path.split('/').any((seg) => seg == '.' || seg == '..')) {
      return null;
    }
  }

  final normalized = 'https://$host$tail';
  final uri = Uri.tryParse(normalized);
  if (uri == null ||
      uri.scheme != 'https' ||
      uri.host.toLowerCase() != host ||
      uri.hasPort ||
      uri.userInfo.isNotEmpty) {
    return null;
  }
  return uri.toString();
}

AccountVerificationInfo? _extractFromDecodedObject(Object? decoded) {
  if (decoded is List) {
    for (final item in decoded) {
      final hit = _extractFromDecodedObject(item);
      if (hit != null) return hit;
    }
    return null;
  }
  if (decoded is! Map) return null;

  final reason = decoded['reason']?.toString().trim().toUpperCase();
  final type = decoded['@type']?.toString().trim() ?? '';
  if (reason == 'VALIDATION_REQUIRED' &&
      (type.isEmpty ||
          type == 'type.googleapis.com/google.rpc.ErrorInfo')) {
    final meta = decoded['metadata'];
    if (meta is Map) {
      final url = sanitizeVerificationUrl(
        (meta['validation_url'] ?? meta['validationUrl'])?.toString(),
        allowedHosts: kVerificationAllowedHosts,
      );
      if (url != null) {
        final learnMore = sanitizeVerificationUrl(
          (meta['validation_learn_more_url'] ?? meta['validationLearnMoreUrl'])
              ?.toString(),
          allowedHosts: kVerificationLearnMoreAllowedHosts,
        );
        return AccountVerificationInfo(
          validationUrl: url,
          learnMoreUrl: learnMore,
        );
      }
    }
  }

  // Recurse into common nested error containers (`error`, `errorMessage`,
  // `details`, `errorDetails`, etc.).
  for (final key in const [
    'errorMessage',
    'error',
    'details',
    'errorDetails',
    'metadata',
  ]) {
    if (!decoded.containsKey(key)) continue;
    final val = decoded[key];
    if (val is String && val.trim().isNotEmpty) {
      final hit = _extractFromString(val);
      if (hit != null) return hit;
    } else if (val is Map || val is List) {
      final hit = _extractFromDecodedObject(val);
      if (hit != null) return hit;
    }
  }
  return null;
}

AccountVerificationInfo? _extractFromString(String? raw) {
  if (raw == null) return null;
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  if (!trimmed.contains('VALIDATION_REQUIRED') &&
      !trimmed.contains('validation_url') &&
      !trimmed.contains('validationUrl')) {
    return null;
  }

  // Try direct JSON parse first.
  if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
    try {
      final decoded = jsonDecode(trimmed);
      final hit = _extractFromDecodedObject(decoded);
      if (hit != null) return hit;
    } on FormatException catch (e) {
      reportCaughtError('VERIFICATION_PARSE', e, null, 'DEBUG');
    }
  }

  // Try embedded JSON object inside RPC error wrapper strings.
  final firstBrace = trimmed.indexOf('{');
  final lastBrace = trimmed.lastIndexOf('}');
  if (firstBrace >= 0 && lastBrace > firstBrace) {
    final slice = trimmed.substring(firstBrace, lastBrace + 1);
    try {
      final decoded = jsonDecode(slice);
      final hit = _extractFromDecodedObject(decoded);
      if (hit != null) return hit;
    } on FormatException catch (e) {
      reportCaughtError('VERIFICATION_PARSE', e, null, 'DEBUG');
    }
  }

  // Fallback for formatted/logged RPC error strings containing both
  // `VALIDATION_REQUIRED` and `validation_url`.
  if (trimmed.contains('VALIDATION_REQUIRED')) {
    final urlMatch = _kValidationUrlPairRe.firstMatch(trimmed);
    final url = sanitizeVerificationUrl(
      urlMatch?.group(1),
      allowedHosts: kVerificationAllowedHosts,
    );
    if (url != null) {
      final learnMoreMatch = _kLearnMoreUrlPairRe.firstMatch(trimmed);
      final learnMore = sanitizeVerificationUrl(
        learnMoreMatch?.group(1),
        allowedHosts: kVerificationLearnMoreAllowedHosts,
      );
      return AccountVerificationInfo(
        validationUrl: url,
        learnMoreUrl: learnMore,
      );
    }
  }
  return null;
}

/// Extracts an [AccountVerificationInfo] from structured error payloads or
/// formatted error strings when the backend reports `VALIDATION_REQUIRED`.
AccountVerificationInfo? parseAccountVerificationRequired({
  Map<String, dynamic>? rawMap,
  String? rawDetails,
  String? fallbackText,
}) {
  if (rawDetails != null && rawDetails.isNotEmpty) {
    final hit = _extractFromString(rawDetails);
    if (hit != null) return hit;
  }
  if (rawMap != null && rawMap.isNotEmpty) {
    final hit = _extractFromDecodedObject(rawMap);
    if (hit != null) return hit;
  }
  if (fallbackText != null && fallbackText.isNotEmpty) {
    final hit = _extractFromString(fallbackText);
    if (hit != null) return hit;
  }
  return null;
}
