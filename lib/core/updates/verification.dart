import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;

import '../diag_reporter.dart';
import 'discovery.dart';
import 'handoff.dart' show AppUpdateHandoff;

typedef SignatureCommandRunner = Future<ProcessResult> Function(
  String executable,
  List<String> arguments, {
  Map<String, String>? environment,
});

/// Google LLC Apple Developer Team ID observed on signed Google macOS binaries
/// (including `agy_acp_server.par`; verify on an official macOS `language_server`
/// binary on macOS hardware because CI only builds Linux and Windows).
const String kGoogleMacOsTeamId = 'EQHXZ8M8AV';

/// Returns true when [operatingSystem] performs only a binary format check
/// because no signature verifier or feed SHA-256 hash is available.
bool isLanguageServerFormatCheckOnly({
  required String operatingSystem,
  bool hasPackageSha256 = false,
}) => operatingSystem == 'linux' && !hasPackageSha256;

/// Returns a concise status label describing the check performed on a backend.
String languageServerCheckLabel({
  required String operatingSystem,
  bool hasPackageSha256 = false,
}) => isLanguageServerFormatCheckOnly(
      operatingSystem: operatingSystem,
      hasPackageSha256: hasPackageSha256,
    )
    ? 'format check'
    : 'verified';

/// Validates [path] as a regular executable matching the current platform.
///
/// On Linux without a feed-supplied SHA-256 hash this performs a format check
/// only (ELF header/architecture), not cryptographic signature verification.
Future<void> verifyInstalledLanguageServer(
  String path, {
  SignatureCommandRunner runCommand = Process.run,
}) async {
  final binary = File(path).absolute;
  if (!hasOriginalLanguageServerName(binary.path) ||
      await FileSystemEntity.type(binary.path, followLinks: false) !=
      FileSystemEntityType.file) {
    throw FileSystemException('Expected a regular language_server executable', path);
  }
  final resolved = await binary.resolveSymbolicLinks();
  final before = await binary.stat();
  if (!Platform.isWindows && (before.mode & 0x49) == 0) {
    throw FileSystemException('language_server is not executable', path);
  }
  await _validateExtractedBinary(binary);
  await verifyLanguageServerSignature(
    binary.path,
    operatingSystem: Platform.operatingSystem,
    runCommand: runCommand,
  );
  final after = await binary.stat();
  if (after.size != before.size || after.modified != before.modified ||
      after.changed != before.changed || after.mode != before.mode ||
      await FileSystemEntity.type(binary.path, followLinks: false) !=
          FileSystemEntityType.file ||
      !p.equals(resolved, await binary.resolveSymbolicLinks())) {
    throw FileSystemException('language_server changed during verification', path);
  }
}

Future<void> _validateExtractedBinary(File file) async {
  final binary = await file.open();
  try {
    final bytes = await binary.read(64);
    final header = ByteData.sublistView(bytes);
    final arm = normalizedCpuArch() == 'arm64';
    var valid = false;
    if (bytes.length == 64 &&
        Platform.isWindows &&
        header.getUint16(0) == 0x4d5a) {
      final offset = header.getUint32(60, Endian.little);
      if (offset >= 64 && offset + 24 <= await binary.length()) {
        await binary.setPosition(offset);
        final pe = ByteData.sublistView(await binary.read(24));
        valid =
            pe.lengthInBytes == 24 &&
            pe.getUint32(0) == 0x50450000 &&
            pe.getUint16(4, Endian.little) == (arm ? 0xaa64 : 0x8664);
      }
    } else if (bytes.length == 64 && Platform.isLinux) {
      // Format check only: Linux binaries are unsigned and rely on HTTPS to
      // storage.googleapis.com/antigravity-public unless the feed adds a hash.
      final type = header.getUint16(16, Endian.little);
      valid =
          header.getUint32(0) == 0x7f454c46 &&
          bytes[4] == 2 &&
          bytes[5] == 1 &&
          (type == 2 || type == 3) &&
          header.getUint16(18, Endian.little) == (arm ? 183 : 62);
    } else if (bytes.length == 64 && Platform.isMacOS) {
      final cpu = arm ? 0x0100000c : 0x01000007;
      final magic = header.getUint32(0);
      if (magic == 0xcffaedfe) {
        valid =
            header.getUint32(4, Endian.little) == cpu &&
            header.getUint32(12, Endian.little) == 2; // MH_EXECUTE
      } else if (magic == 0xcafebabe || magic == 0xcafebabf) {
        final count = header.getUint32(4);
        final entrySize = magic == 0xcafebabf ? 32 : 20;
        if (count > 0 &&
            count <= 32 &&
            8 + count * entrySize < await binary.length()) {
          await binary.setPosition(8);
          final entries = ByteData.sublistView(
            await binary.read(count * entrySize),
          );
          for (var index = 0; index < entries.lengthInBytes ~/ entrySize; index++) {
            if (entries.getUint32(index * entrySize) == cpu) valid = true;
          }
        }
      }
    }
    if (!valid) {
      throw const FormatException(
        'Invalid language_server executable for this platform',
      );
    }
  } finally {
    await binary.close();
  }
}

@visibleForTesting
Future<void> verifyLanguageServerSignature(
  String path, {
  required String operatingSystem,
  SignatureCommandRunner runCommand = Process.run,
}) async {
  if (operatingSystem == 'windows') {
    final powershell = AppUpdateHandoff.resolveWindowsPowerShellPath(
      Platform.environment,
    );
    final ProcessResult result;
    try {
      result = await runCommand(
        powershell,
        const [
          '-NoProfile',
          '-NonInteractive',
          '-Command',
          r'$ErrorActionPreference = "Stop"; '
              r'$s = Get-AuthenticodeSignature -LiteralPath $env:AGY_VERIFY_PATH; '
              r'@{status = $s.Status.ToString(); subject = $s.SignerCertificate.Subject} '
              r'| ConvertTo-Json -Compress',
        ],
        environment: {'AGY_VERIFY_PATH': path},
      );
    } on ProcessException {
      throw StateError(
        'Cannot verify the language_server signature. '
        'Make sure Windows PowerShell is available and retry.',
      );
    }

    if (result.exitCode != 0) {
      throw const FormatException(
        'Windows PowerShell could not verify the language_server signature',
      );
    }
    final Object? signature;
    try {
      signature = jsonDecode(result.stdout as String);
    } on FormatException {
      throw const FormatException(
        'Windows PowerShell returned an unreadable signature result',
      );
    }
    if (signature is! Map<String, dynamic> || signature['status'] != 'Valid') {
      throw const FormatException(
        'The language_server Authenticode signature is invalid',
      );
    }

    final subject = signature['subject'];
    if (subject is! String || !_hasGoogleOrganization(subject)) {
      throw const FormatException('The language_server signer must be Google LLC');
    }
  } else if (operatingSystem == 'macos') {
    const codesign = '/usr/bin/codesign';
    try {
      final verified = await runCommand(codesign, [
        '--verify',
        '--strict',
        '--deep',
        '-R=anchor apple generic and certificate leaf[subject.OU] = "$kGoogleMacOsTeamId"',
        path,
      ]);
      if (verified.exitCode != 0) {
        throw const FormatException(
          'The language_server code signature is invalid',
        );
      }

      final details = await runCommand(codesign, ['-dv', '--verbose=2', path]);
      if (details.exitCode != 0) {
        throw const FormatException(
          'codesign could not inspect the language_server signer',
        );
      }
      final stderrText = '${details.stderr}';
      final stdoutText = '${details.stdout}';
      final rawDetails =
          (stderrText.contains('Authority=') ||
              stderrText.contains('TeamIdentifier='))
          ? stderrText
          : stdoutText;
      final detailLines = const LineSplitter().convert(rawDetails);
      final hasExecutablePrefix = detailLines.any(
        (line) => line.startsWith('Executable='),
      );
      final metadataStart = hasExecutablePrefix
          ? detailLines.lastIndexWhere(
              (line) =>
                  line.startsWith('Format=') ||
                  line.startsWith('CodeDirectory '),
            )
          : 0;
      final metadataLines = metadataStart >= 0
          ? detailLines.sublist(metadataStart)
          : const <String>[];
      final authority = metadataLines
          .where((line) => line.startsWith('Authority='))
          .firstOrNull;
      final teamId = metadataLines
          .where((line) => line.startsWith('TeamIdentifier='))
          .lastOrNull;
      if (authority == null ||
          !RegExp(
            r'^Authority=Developer ID Application: Google LLC(?: \(' +
                kGoogleMacOsTeamId +
                r'\))?$',
          ).hasMatch(authority) ||
          teamId != 'TeamIdentifier=$kGoogleMacOsTeamId') {
        throw const FormatException(
          'The language_server signer must be Google LLC',
        );
      }
    } on ProcessException {
      throw StateError(
        'Cannot verify the language_server signature. '
        'Make sure macOS codesign is available and retry.',
      );
    }
  }
}

bool _hasGoogleOrganization(String subject) {
  // Keep separators inside quoted or escaped values in the same RDN token.
  final token = RegExp(
    r'((?:[^,+"\\]|\\[\s\S]|"(?:[^"\\]|\\[\s\S])*")+)(?:([,+])|$)',
  );
  final orgAttr = RegExp(r'^O\s*=', caseSensitive: false);
  final googleOrg = RegExp(r'^O\s*=\s*(?:Google LLC|"Google LLC")$');
  var end = 0;
  var totalOrgCount = 0;
  var googleCount = 0;
  var prevSep = '';
  for (final match in token.allMatches(subject)) {
    if (match.start != end) return false;
    end = match.end;
    final attribute = match.group(1)!.trim();
    final nextSep = match.group(2) ?? '';
    if (orgAttr.hasMatch(attribute)) {
      if (prevSep == '+' || nextSep == '+') return false;
      totalOrgCount++;
      if (googleOrg.hasMatch(attribute)) {
        googleCount++;
      } else {
        return false;
      }
    }
    prevSep = nextSep;
  }
  return end == subject.length && totalOrgCount == 1 && googleCount == 1;
}

final RegExp _kStrictBase64 = RegExp(r'^[A-Za-z0-9+/]+={0,2}$');
const String _kUntrustedCommentPrefix = 'untrusted comment:';
const String _kSigUntrustedCommentPrefix = 'untrusted comment: ';
const String _kTrustedCommentPrefix = 'trusted comment: ';
const int _kMinisignPubKeyBytes = 42;
const int _kMinisignSigBytes = 74;
const int _kMinisignKeyIdOffset = 2;
const int _kMinisignKeyIdLength = 8;
const int _kEd25519SigLength = 64;

Uint8List? _decodeStrictBase64(String raw) {
  if (raw.isEmpty ||
      raw.length % 4 != 0 ||
      !_kStrictBase64.hasMatch(raw)) {
    return null;
  }
  final Uint8List decoded;
  try {
    decoded = base64.decode(raw);
  } on FormatException catch (e, st) {
    reportCaughtError('APP_UPDATER_MINISIGN_BASE64', e, st, 'DEBUG');
    return null;
  }
  if (base64.encode(decoded) != raw) return null;
  return decoded;
}

List<String>? _splitMinisignLines(String raw) {
  var body = raw;
  if (body.endsWith('\r\n')) {
    body = body.substring(0, body.length - 2);
  } else if (body.endsWith('\n')) {
    body = body.substring(0, body.length - 1);
  }
  if (body.isEmpty) return null;
  final lines = body.split(RegExp(r'\r?\n'));
  for (final line in lines) {
    if (line.isEmpty || line.contains('\r') || line.contains('\n')) {
      return null;
    }
  }
  return lines;
}

bool _bytesEqual(Uint8List a, int aOffset, Uint8List b, int bOffset, int len) {
  for (var i = 0; i < len; i++) {
    if (a[aOffset + i] != b[bOffset + i]) return false;
  }
  return true;
}

/// Verifies a minisign [signature] over raw [message] bytes against [publicKey].
///
/// Accepts [publicKey] as either a 2-line `.pub` file
/// (`untrusted comment: ...\n<base64>`) or a single `<base64>` line encoding
/// 42 bytes (`"Ed"`, 8-byte key ID, 32-byte Ed25519 public key).
///
/// Requires [signature] to contain strictly 4 non-empty lines supporting both
/// legacy `"Ed"` (raw message) and prehashed `"ED"` (`BLAKE2b-512(message)`)
/// algorithms, matching key ID, and valid Ed25519 data and global signatures.
/// Returns `false` on any malformed input or verification failure.
Future<bool> verifyMinisign(
  Uint8List message,
  String signature,
  String publicKey,
) async {
  try {
    final pubLines = _splitMinisignLines(publicKey.trim());
    if (pubLines == null) return false;
    final String pubB64;
    if (pubLines.length == 1) {
      pubB64 = pubLines[0];
    } else if (pubLines.length == 2 &&
        pubLines[0].startsWith(_kUntrustedCommentPrefix)) {
      pubB64 = pubLines[1];
    } else {
      return false;
    }
    final pubDecoded = _decodeStrictBase64(pubB64);
    if (pubDecoded == null || pubDecoded.length != _kMinisignPubKeyBytes) {
      return false;
    }
    // Public key algorithm must be "Ed" (0x45, 0x64).
    if (pubDecoded[0] != 0x45 || pubDecoded[1] != 0x64) return false;
    final pubKeyBytes = Uint8List.sublistView(
      pubDecoded,
      _kMinisignKeyIdOffset + _kMinisignKeyIdLength,
      _kMinisignPubKeyBytes,
    );

    final sigLines = _splitMinisignLines(signature);
    if (sigLines == null || sigLines.length != 4) return false;
    if (!sigLines[0].startsWith(_kSigUntrustedCommentPrefix)) return false;
    if (!sigLines[2].startsWith(_kTrustedCommentPrefix)) return false;

    final sigDecoded = _decodeStrictBase64(sigLines[1]);
    if (sigDecoded == null || sigDecoded.length != _kMinisignSigBytes) {
      return false;
    }
    final bool isPrehashed;
    if (sigDecoded[0] == 0x45 && sigDecoded[1] == 0x64) {
      // "Ed": pure Ed25519 over raw message bytes.
      isPrehashed = false;
    } else if (sigDecoded[0] == 0x45 && sigDecoded[1] == 0x44) {
      // "ED": Ed25519 over BLAKE2b-512(message).
      isPrehashed = true;
    } else {
      return false;
    }
    if (!_bytesEqual(
      pubDecoded,
      _kMinisignKeyIdOffset,
      sigDecoded,
      _kMinisignKeyIdOffset,
      _kMinisignKeyIdLength,
    )) {
      return false;
    }
    final sigBytes = Uint8List.sublistView(
      sigDecoded,
      _kMinisignKeyIdOffset + _kMinisignKeyIdLength,
      _kMinisignSigBytes,
    );
    final trustedCommentBody = sigLines[2].substring(
      _kTrustedCommentPrefix.length,
    );
    final globalSigBytes = _decodeStrictBase64(sigLines[3]);
    if (globalSigBytes == null || globalSigBytes.length != _kEd25519SigLength) {
      return false;
    }

    final ed25519 = Ed25519();
    final edPubKey = SimplePublicKey(pubKeyBytes, type: KeyPairType.ed25519);
    final List<int> signedPayload;
    if (isPrehashed) {
      final hash = await Blake2b(hashLengthInBytes: 64).hash(message);
      if (hash.bytes.length != 64) return false;
      signedPayload = hash.bytes;
    } else {
      signedPayload = message;
    }

    final dataValid = await ed25519.verify(
      signedPayload,
      signature: Signature(sigBytes, publicKey: edPubKey),
    );
    if (!dataValid) return false;

    final commentBytes = utf8.encode(trustedCommentBody);
    final globalPayload = Uint8List(sigBytes.length + commentBytes.length)
      ..setAll(0, sigBytes)
      ..setAll(sigBytes.length, commentBytes);
    return await ed25519.verify(
      globalPayload,
      signature: Signature(globalSigBytes, publicKey: edPubKey),
    );
  } catch (e, st) {
    reportCaughtError('APP_UPDATER_MINISIGN', e, st, 'DEBUG');
    return false;
  }
}
