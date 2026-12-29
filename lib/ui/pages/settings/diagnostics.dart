import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import '../../../l10n/strings.dart';
import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/models.dart';
import '../../theme.dart';

import 'controls.dart';

const int _kSupportDiagnosticsIsolateLineThreshold = 64;
const int _kSupportDiagnosticsIsolateCharThreshold = 16 * 1024;

Future<void> exportSupportLogs(BuildContext context, AgyController ctrl) async {
  try {
    final savedTarget = await exportSupportDiagnostics(ctrl);
    if (savedTarget == null) return;
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(context.tr('Saved diagnostics to {0}', [savedTarget])),
          duration: const Duration(seconds: 3),
        ),
      );
    }
  } catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(context.tr('Failed to save diagnostics: {0}', [e]))),
      );
    }
  }
}

Widget logsCard(BuildContext context, AgyController ctrl, SettingsPageId page) {
  final theme = Theme.of(context);
  final scheme = theme.colorScheme;
  final lines = ctrl.logs;
  return ExpressiveCard(
    color: Colors.transparent,
    corner: 10,
    padding: const EdgeInsets.all(12),
    child: lines.isEmpty
        ? Text(
            context.tr('No logs yet.'),
            style: theme.textTheme.bodyMedium?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          )
        : ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 220),
            child: SingleChildScrollView(
              key: PageStorageKey(('serverLogs', page)),
              primary: false,
              reverse: true,
              child: SelectableText(
                lines.map(redactSupportLogLine).join('\n'),
                style: theme.textTheme.bodySmall?.copyWith(
                  fontFamily: kCodeFontFamily,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          ),
  );
}

final RegExp _supportLogCookieHeaderPattern = RegExp(
  r'\b((?:set-)?cookie[ \t]*:[ \t]*)(?!\[REDACTED\][ \t]*(?:\r?\n|$))[^ \t\r\n](?:[^\r\n]|\r+[^\r\n])*',
  caseSensitive: false,
);
final RegExp _supportLogBearerPattern = RegExp(
  r'\bBearer(?:[ \t]+|%20)(?:[A-Za-z0-9._~+/=-]|%[0-9A-Fa-f]{2})+',
  caseSensitive: false,
);
final RegExp _supportLogGoogleApiKeyPattern = RegExp(
  r'\bAIza[0-9A-Za-z\-_]{20,}',
);
final RegExp _supportLogGoogleOAuthTokenPattern = RegExp(
  r'\bya29\.(?:[A-Za-z0-9._~+/=-]|%[0-9A-Fa-f]{2})+',
);
final RegExp _supportLogGoogleRefreshTokenPattern = RegExp(
  r'\b1//0[\w-]+',
);
final RegExp _supportLogGoogleOAuthCodePattern = RegExp(
  r'\b4/0A[\w-]+',
);
final RegExp _supportLogGitHubTokenPattern = RegExp(
  r'\b(?:gh[pousr]_[A-Za-z0-9_]{4,}|github_pat_[A-Za-z0-9_]{4,})',
);
final RegExp _supportLogQueryParamPattern = RegExp(
  r'''([?&](?:code_challenge|access_token|refresh_token|code|state)=)(?!\[REDACTED)[^&\s#"'<>\\]+''',
  caseSensitive: false,
);
final RegExp _supportLogAuthSchemePrefixPattern = RegExp(
  r'^(?:Bearer|Basic|Token|ApiKey)(?:[ \t]+|%20)',
  caseSensitive: false,
);
final RegExp _supportLogQuotedSensitiveEscapedDqPattern = RegExp(
  r'''(\b(?:[A-Za-z0-9_]*(?:api[_-]?key|password|token|secret)|(?:csrf|access|refresh|id|auth)[_-]?token|client[_-]?secret|(?:set[_-]?)?cookie|authorization|passphrase|pass|pwd)(?:\\?")?[ \t]*[:=][ \t]*\\")((?:\\\\\\\\|\\\\\\"|\\\\[^"\\\r\n]|\\[^"\\\r\n]|[^"\\\r\n])*)(\\"|\\\\$|[\r\n]|$)''',
  caseSensitive: false,
);
final RegExp _supportLogQuotedSensitiveDqPattern = RegExp(
  r'''(\b(?:[A-Za-z0-9_]*(?:api[_-]?key|password|token|secret)|(?:csrf|access|refresh|id|auth)[_-]?token|client[_-]?secret|(?:set[_-]?)?cookie|authorization|passphrase|pass|pwd)"?[ \t]*[:=][ \t]*")((?:\\.|[^"\\\r\n])*)("|[\r\n]|$)''',
  caseSensitive: false,
);
final RegExp _supportLogQuotedSensitiveSqPattern = RegExp(
  r'''(\b(?:[A-Za-z0-9_]*(?:api[_-]?key|password|token|secret)|(?:csrf|access|refresh|id|auth)[_-]?token|client[_-]?secret|(?:set[_-]?)?cookie|authorization|passphrase|pass|pwd)'?[ \t]*[:=][ \t]*')((?:\\.|[^'\\\r\n])*)('|[\r\n]|$)''',
  caseSensitive: false,
);
final RegExp _supportLogSensitiveFieldPattern = RegExp(
  r'''\b((?:[A-Za-z0-9_]*(?:api[_-]?key|password|token|secret)|(?:csrf|access|refresh|id|auth)[_-]?token|client[_-]?secret|(?:set[_-]?)?cookie|authorization|passphrase|pass|pwd)(?:\\?["'])?[ \t]*[:=][ \t]*(?:\\?["'])?)(?!(?:(?:Bearer|Basic|Token|ApiKey)(?:[ \t]+|%20))?\[REDACTED)((?:(?:Bearer|Basic|Token|ApiKey)(?:[ \t]+|%20))?)(?:[^\s"',}\]\)>&;#\\]|\\[^"'\s])+''',
  caseSensitive: false,
);
final RegExp _supportLogEmailPattern = RegExp(
  r'\b[A-Za-z0-9_%+-](?:[A-Za-z0-9._%+-]{0,62}[A-Za-z0-9_%+-])?@(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.){1,16}[A-Za-z]{2,24}\b',
);
final RegExp _supportLogTrailingDelimPattern = RegExp(r'''[\s:="'\\]+$''');

bool _isPasswordLikePrefix(String prefix) {
  final key = prefix
      .replaceFirst(_supportLogTrailingDelimPattern, '')
      .toLowerCase();
  return key.endsWith('password') ||
      key == 'passphrase' ||
      key == 'pass' ||
      key == 'pwd';
}

String _redactQuotedSensitiveMatch(Match match) {
  final prefix = match.group(1) ?? '';
  final value = match.group(2) ?? '';
  final close = match.group(3) ?? '';
  if (value.isEmpty || value == '[REDACTED]' || value == '[REDACTED_API_KEY]') {
    return match.group(0) ?? '';
  }
  if (!_isPasswordLikePrefix(prefix)) {
    final schemeMatch = _supportLogAuthSchemePrefixPattern.firstMatch(value);
    if (schemeMatch != null) {
      final scheme = schemeMatch.group(0) ?? '';
      final rest = value.substring(schemeMatch.end);
      if (rest.isEmpty || rest == '[REDACTED]') {
        return match.group(0) ?? '';
      }
      return '$prefix$scheme[REDACTED]$close';
    }
  }
  return '$prefix[REDACTED]$close';
}

String _redactSupportLogEmails(String input) {
  if (!input.contains('@')) return input;
  return input.replaceAllMapped(_supportLogEmailPattern, (match) {
    final email = match.group(0) ?? '';
    final after = match.end < input.length ? input[match.end] : '';
    if (after == ':' && email.toLowerCase().startsWith('git@')) {
      return email;
    }
    return '[REDACTED_EMAIL]';
  });
}

@visibleForTesting
String redactSupportLogLine(String input) {
  final redacted = input
      .replaceAllMapped(
        _supportLogCookieHeaderPattern,
        (match) => '${match.group(1) ?? ''}[REDACTED]',
      )
      .replaceAll(_supportLogBearerPattern, 'Bearer [REDACTED]')
      .replaceAll(_supportLogGoogleApiKeyPattern, '[REDACTED_API_KEY]')
      .replaceAll(_supportLogGoogleOAuthTokenPattern, '[REDACTED]')
      .replaceAll(_supportLogGitHubTokenPattern, '[REDACTED]')
      .replaceAllMapped(
        _supportLogQueryParamPattern,
        (match) => '${match.group(1) ?? ''}[REDACTED]',
      )
      .replaceAllMapped(
        _supportLogQuotedSensitiveEscapedDqPattern,
        _redactQuotedSensitiveMatch,
      )
      .replaceAllMapped(
        _supportLogQuotedSensitiveDqPattern,
        _redactQuotedSensitiveMatch,
      )
      .replaceAllMapped(
        _supportLogQuotedSensitiveSqPattern,
        _redactQuotedSensitiveMatch,
      )
      .replaceAllMapped(
        _supportLogSensitiveFieldPattern,
        (match) => '${match.group(1) ?? ''}${match.group(2) ?? ''}[REDACTED]',
      )
      .replaceAll(_supportLogGoogleRefreshTokenPattern, '[REDACTED]')
      .replaceAll(_supportLogGoogleOAuthCodePattern, '[REDACTED]');
  return _redactSupportLogEmails(redacted);
}

final RegExp _languageServerVersionLogPattern = RegExp(
  r'Language server version:\s*v?(\d+(?:\.\d+)+(?:-[A-Za-z0-9._-]+)?)',
  caseSensitive: false,
);

/// Extracts the most recently logged `Language server version:` reported by
/// the running `language_server` process, if present.
@visibleForTesting
String? extractRunningLanguageServerVersion(Iterable<String> logs) {
  String? found;
  for (final line in logs) {
    final m = _languageServerVersionLogPattern.firstMatch(line);
    if (m != null) {
      final v = m.group(1)?.trim();
      if (v != null && v.isNotEmpty) found = v;
    }
  }
  return found;
}

String _buildSupportDiagnostics({
  required String timestamp,
  required String osInfo,
  required String serverState,
  required String backendVersion,
  required String executionMode,
  required int modelsCount,
  required int conversationsCount,
  required int mcpServersCount,
  required List<String> logs,
}) {
  final runningVersion = extractRunningLanguageServerVersion(logs);
  final effectiveBackendVersion = backendVersion.trim().isNotEmpty
      ? backendVersion.trim()
      : (runningVersion ?? '');
  final buf = StringBuffer()
    ..writeln('=== Repultion Support Diagnostics (Redacted) ===')
    ..writeln('Timestamp: $timestamp')
    ..writeln('OS: $osInfo')
    ..writeln('Server state: $serverState')
    ..writeln('Backend version: $effectiveBackendVersion');
  if (runningVersion != null &&
      runningVersion.isNotEmpty &&
      runningVersion != effectiveBackendVersion) {
    buf.writeln('Language server version: $runningVersion');
  }
  buf
    ..writeln('Execution mode: $executionMode')
    ..writeln('Models loaded: $modelsCount')
    ..writeln('Conversations: $conversationsCount')
    ..writeln('MCP servers: $mcpServersCount')
    ..writeln('')
    ..writeln('=== Language Server Logs (${logs.length} lines) ===');
  for (final line in logs) {
    buf.writeln(redactSupportLogLine(line));
  }
  return buf.toString();
}

@visibleForTesting
String formatSupportDiagnostics(AgyController ctrl, {DateTime? now}) {
  return _buildSupportDiagnostics(
    timestamp: (now ?? DateTime.now()).toUtc().toIso8601String(),
    osInfo: '${Platform.operatingSystem} ${Platform.operatingSystemVersion}',
    serverState: ctrl.serverStatus.state,
    backendVersion: ctrl.backendUpdateStatus.currentVersion,
    executionMode: ctrl.executionMode,
    modelsCount: ctrl.models.length,
    conversationsCount: ctrl.conversations.length,
    mcpServersCount: ctrl.mcpServers.length,
    logs: ctrl.logs,
  );
}

@visibleForTesting
Future<String?> exportSupportDiagnostics(
  AgyController ctrl, {
  Future<Uri?> Function({
    required String dialogTitle,
    required String fileName,
    required Uint8List bytes,
  })? saveFilePicker,
  DateTime? now,
}) async {
  final logs = List<String>.of(ctrl.logs, growable: false);
  final totalChars = logs.fold<int>(0, (sum, line) => sum + line.length);
  final timestamp = (now ?? DateTime.now()).toUtc().toIso8601String();
  final osInfo = '${Platform.operatingSystem} ${Platform.operatingSystemVersion}';
  final serverState = ctrl.serverStatus.state;
  final backendVersion = ctrl.backendUpdateStatus.currentVersion;
  final executionMode = ctrl.executionMode;
  final modelsCount = ctrl.models.length;
  final conversationsCount = ctrl.conversations.length;
  final mcpServersCount = ctrl.mcpServers.length;
  final useIsolate = logs.length >= _kSupportDiagnosticsIsolateLineThreshold ||
      totalChars >= _kSupportDiagnosticsIsolateCharThreshold;
  final bytes = useIsolate
      ? await Isolate.run(() {
          final diagnostics = _buildSupportDiagnostics(
            timestamp: timestamp,
            osInfo: osInfo,
            serverState: serverState,
            backendVersion: backendVersion,
            executionMode: executionMode,
            modelsCount: modelsCount,
            conversationsCount: conversationsCount,
            mcpServersCount: mcpServersCount,
            logs: logs,
          );
          return Uint8List.fromList(utf8.encode(diagnostics));
        })
      : Uint8List.fromList(
          utf8.encode(
            _buildSupportDiagnostics(
              timestamp: timestamp,
              osInfo: osInfo,
              serverState: serverState,
              backendVersion: backendVersion,
              executionMode: executionMode,
              modelsCount: modelsCount,
              conversationsCount: conversationsCount,
              mcpServersCount: mcpServersCount,
              logs: logs,
            ),
          ),
        );
  final pickSaveUri = saveFilePicker ??
      ({
        required String dialogTitle,
        required String fileName,
        required Uint8List bytes,
      }) =>
          FilePicker.saveFile(
            dialogTitle: dialogTitle,
            fileName: fileName,
            bytes: bytes,
          );
  final saveUri = await pickSaveUri(
    dialogTitle: translate(ctrl.settings.uiLanguage, 'Save Redacted Support Diagnostics'),
    fileName: 'agy_client_diagnostics.txt',
    bytes: bytes,
  );
  if (saveUri == null) return null;
  final outPath = saveUri.isScheme('file')
      ? fileUriToPath(saveUri.toString())
      : (saveUri.scheme.isEmpty && saveUri.path.isNotEmpty
          ? saveUri.toFilePath(windows: Platform.isWindows)
          : '');
  if (outPath.isNotEmpty) {
    // Unconditionally overwrite the user-selected file: FilePicker.saveFile may
    // ignore bytes or leave stale bytes intact when overwriting an existing file.
    await File(outPath).writeAsBytes(bytes, flush: true);
    return outPath;
  }
  return saveUri.toString();
}
