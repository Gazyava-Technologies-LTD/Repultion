import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../../core/models.dart';
import '../../theme.dart';

import 'controls.dart';

Future<void> exportSupportLogs(BuildContext context, AgyController ctrl) async {
  try {
    final savedTarget = await exportSupportDiagnostics(ctrl);
    if (savedTarget == null) return;
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Saved diagnostics to $savedTarget'),
          duration: const Duration(seconds: 3),
        ),
      );
    }
  } catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to save diagnostics: $e')),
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
            'No logs yet.',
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
                lines.join('\n'),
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
  r'\b((?:set-)?cookie[ \t]*:[ \t]*)(?!\[REDACTED\][ \t]*(?:\r|\n|$))[^ \t\r\n][^\r\n]*',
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
final RegExp _supportLogQuotedPasswordEscapedDqPattern = RegExp(
  r'''(\b(?:password|passphrase|pass|pwd)\\?"[ \t]*[:=][ \t]*\\")((?:\\\\\\\\|\\\\\\"|\\\\|\\[^"\\\r\n]|[^"\\\r\n])*)(\\"|[\r\n]|$)''',
  caseSensitive: false,
);
final RegExp _supportLogQuotedPasswordDqPattern = RegExp(
  r'''(\b(?:password|passphrase|pass|pwd)"?[ \t]*[:=][ \t]*")((?:\\.|[^"\\\r\n])*)("|[\r\n]|$)''',
  caseSensitive: false,
);
final RegExp _supportLogQuotedPasswordSqPattern = RegExp(
  r'''(\b(?:password|passphrase|pass|pwd)'?[ \t]*[:=][ \t]*')((?:\\.|[^'\\\r\n])*)('|[\r\n]|$)''',
  caseSensitive: false,
);
final RegExp _supportLogSensitiveFieldPattern = RegExp(
  r'''\b((?:csrf[_-]?token|access[_-]?token|refresh[_-]?token|id[_-]?token|auth[_-]?token|api[_-]?key|client[_-]?secret|authorization|token|password|passphrase|pass|pwd)(?:\\?["'])?[ \t]*[:=][ \t]*(?:\\?["'])?)(?!(?:(?:Bearer|Basic|Token|ApiKey)(?:[ \t]+|%20))?\[REDACTED)((?:(?:Bearer|Basic|Token|ApiKey)(?:[ \t]+|%20))?)[^\s"',}\]\)>&;#\\]+''',
  caseSensitive: false,
);
final RegExp _supportLogEmailPattern = RegExp(
  r'\b[A-Za-z0-9_%+-](?:[A-Za-z0-9._%+-]{0,62}[A-Za-z0-9_%+-])?@(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.){1,16}[A-Za-z]{2,24}\b',
);

String _redactQuotedPasswordMatch(Match match) {
  final value = match.group(2) ?? '';
  if (value.isEmpty || value == '[REDACTED]') {
    return match.group(0) ?? '';
  }
  return '${match.group(1) ?? ''}[REDACTED]${match.group(3) ?? ''}';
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
        _supportLogQuotedPasswordEscapedDqPattern,
        _redactQuotedPasswordMatch,
      )
      .replaceAllMapped(
        _supportLogQuotedPasswordDqPattern,
        _redactQuotedPasswordMatch,
      )
      .replaceAllMapped(
        _supportLogQuotedPasswordSqPattern,
        _redactQuotedPasswordMatch,
      )
      .replaceAllMapped(
        _supportLogSensitiveFieldPattern,
        (match) => '${match.group(1) ?? ''}${match.group(2) ?? ''}[REDACTED]',
      )
      .replaceAll(_supportLogGoogleRefreshTokenPattern, '[REDACTED]')
      .replaceAll(_supportLogGoogleOAuthCodePattern, '[REDACTED]');
  return _redactSupportLogEmails(redacted);
}

@visibleForTesting
String formatSupportDiagnostics(AgyController ctrl, {DateTime? now}) {
  final timestamp = (now ?? DateTime.now()).toUtc().toIso8601String();
  final buf = StringBuffer()
    ..writeln('=== Repultion Support Diagnostics (Redacted) ===')
    ..writeln('Timestamp: $timestamp')
    ..writeln('OS: ${Platform.operatingSystem} ${Platform.operatingSystemVersion}')
    ..writeln('Server state: ${ctrl.serverStatus.state}')
    ..writeln('Backend version: ${ctrl.backendUpdateStatus.currentVersion}')
    ..writeln('Execution mode: ${ctrl.executionMode}')
    ..writeln('Models loaded: ${ctrl.models.length}')
    ..writeln('Conversations: ${ctrl.conversations.length}')
    ..writeln('MCP servers: ${ctrl.mcpServers.length}')
    ..writeln('')
    ..writeln('=== Language Server Logs (${ctrl.logs.length} lines) ===');
  for (final line in ctrl.logs) {
    buf.writeln(redactSupportLogLine(line));
  }
  return buf.toString();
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
  final diagnostics = formatSupportDiagnostics(ctrl, now: now);
  final bytes = Uint8List.fromList(utf8.encode(diagnostics));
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
    dialogTitle: 'Save Redacted Support Diagnostics',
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
