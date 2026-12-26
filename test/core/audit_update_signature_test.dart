import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:agy_client/core/app_updater.dart';
import 'package:agy_client/core/diag_reporter.dart';
import 'package:agy_client/core/updates/verification.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

class _FakeHeaders implements HttpHeaders {
  final Map<String, String> values = {};

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    values[name.toLowerCase()] = value.toString();
  }

  @override
  String? value(String name) => values[name.toLowerCase()];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeResponse extends Stream<List<int>> implements HttpClientResponse {
  _FakeResponse({
    required this.statusCode,
    required this._stream,
    this.contentLength = -1,
  }) : headers = _FakeHeaders();

  @override
  final int statusCode;

  @override
  final int contentLength;

  @override
  final _FakeHeaders headers;

  final Stream<List<int>> _stream;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeRequest implements HttpClientRequest {
  _FakeRequest(this._closeHandler);

  @override
  final _FakeHeaders headers = _FakeHeaders();

  @override
  bool followRedirects = true;

  final Future<HttpClientResponse> Function(_FakeHeaders headers) _closeHandler;

  @override
  Future<HttpClientResponse> close() => _closeHandler(headers);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeHttpClient implements HttpClient {
  _FakeHttpClient(this._handler);

  final Future<HttpClientResponse> Function(Uri uri, _FakeHeaders headers)
  _handler;

  @override
  bool autoUncompress = true;

  @override
  Duration? connectionTimeout;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async =>
      _FakeRequest((headers) => _handler(url, headers));

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeProcess implements Process {
  @override
  Stream<List<int>> get stdout => const Stream<List<int>>.empty();

  @override
  Stream<List<int>> get stderr => const Stream<List<int>>.empty();

  @override
  int get pid => 42424;

  @override
  Future<int> get exitCode async => 0;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) => true;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TestMinisignKeys {
  _TestMinisignKeys(this.keyPair, this.publicKeyBytes, this.keyId);

  final SimpleKeyPair keyPair;
  final Uint8List publicKeyBytes;
  final Uint8List keyId;

  static Future<_TestMinisignKeys> generate({List<int>? keyId}) async {
    final algorithm = Ed25519();
    final keyPair = await algorithm.newKeyPair();
    final pub = await keyPair.extractPublicKey();
    final id = Uint8List.fromList(
      keyId ?? const [0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88],
    );
    return _TestMinisignKeys(keyPair, Uint8List.fromList(pub.bytes), id);
  }

  String singleLinePublicKey({List<int> alg = const [0x45, 0x64]}) {
    final raw = Uint8List(42)
      ..setAll(0, alg)
      ..setAll(2, keyId)
      ..setAll(10, publicKeyBytes);
    return base64.encode(raw);
  }

  String twoLinePublicKey({
    String lineEnding = '\n',
    bool trailingNewline = true,
  }) =>
      'untrusted comment: ephemeral test key$lineEnding'
      '${singleLinePublicKey()}'
      '${trailingNewline ? lineEnding : ''}';

  Future<String> sign(
    Uint8List message, {
    bool prehashed = true,
    String untrustedComment = 'signature from ephemeral test key',
    String trustedComment = 'timestamp:1766688000\tfile:SHA256SUMS\thashed',
    String lineEnding = '\n',
    bool trailingNewline = true,
    List<int>? sigAlgOverride,
    List<int>? keyIdOverride,
  }) async {
    final ed25519 = Ed25519();
    final payload = prehashed
        ? (await Blake2b(hashLengthInBytes: 64).hash(message)).bytes
        : message;
    final dataSig = await ed25519.sign(payload, keyPair: keyPair);
    final alg = sigAlgOverride ?? (prehashed ? [0x45, 0x44] : [0x45, 0x64]);
    final id = keyIdOverride ?? keyId;
    final sigLineBytes = Uint8List(74)
      ..setAll(0, alg)
      ..setAll(2, id)
      ..setAll(10, dataSig.bytes);

    final commentBytes = utf8.encode(trustedComment);
    final globalPayload = Uint8List(dataSig.bytes.length + commentBytes.length)
      ..setAll(0, dataSig.bytes)
      ..setAll(dataSig.bytes.length, commentBytes);
    final globalSig = await ed25519.sign(globalPayload, keyPair: keyPair);

    return 'untrusted comment: $untrustedComment$lineEnding'
        '${base64.encode(sigLineBytes)}$lineEnding'
        'trusted comment: $trustedComment$lineEnding'
        '${base64.encode(globalSig.bytes)}'
        '${trailingNewline ? lineEnding : ''}';
  }
}

Map<String, dynamic> _releaseJson({
  required String tag,
  required List<Map<String, dynamic>> assets,
}) => {
  'tag_name': tag,
  'name': 'Repultion $tag',
  'draft': false,
  'prerelease': false,
  'body': 'Release notes for $tag',
  'html_url': 'https://github.com/$kRepultionReleasesRepo/releases/tag/$tag',
  'published_at': '2026-12-25T12:00:00Z',
  'assets': assets,
};

List<Map<String, dynamic>> _standardAssets(
  String tag, {
  String sumsName = 'SHA256SUMS',
  String? sigName = 'SHA256SUMS.minisig',
  String? sigUrl,
  bool sigBeforeSums = false,
}) {
  final base = 'https://github.com/$kRepultionReleasesRepo/releases/download/$tag';
  final setupAsset = {
    'name': 'Repultion-windows-x64-setup.exe',
    'browser_download_url': '$base/Repultion-windows-x64-setup.exe',
    'size': 32,
  };
  final sumsAsset = {
    'name': sumsName,
    'browser_download_url': '$base/$sumsName',
    'size': 128,
  };
  final sigAsset = sigName == null
      ? null
      : {
          'name': sigName,
          'browser_download_url': sigUrl ?? '$base/$sigName',
          'size': 256,
        };
  return [
    setupAsset,
    if (sigBeforeSums && sigAsset != null) sigAsset,
    sumsAsset,
    if (!sigBeforeSums && sigAsset != null) sigAsset,
  ];
}

Future<AppUpdateController> _makeController({
  required Directory tmp,
  required String currentVersion,
  required String updatePublicKey,
  required Future<HttpClientResponse> Function(Uri uri, _FakeHeaders headers)
  handler,
  String signatureCutoverVersion = '0.2.10',
  void Function()? onProcessStarted,
}) async => AppUpdateController(
  currentVersion: currentVersion,
  operatingSystem: 'windows',
  executablePath: r'C:\Users\Dev\AppData\Local\Programs\Repultion\repultion.exe',
  installKindDetector: () async => AppInstallKind.windowsInstaller,
  dataDirResolver: () async => tmp,
  tempDirResolver: () async => tmp,
  updatePublicKey: updatePublicKey,
  signatureCutoverVersion: signatureCutoverVersion,
  beforeRestart: () async {},
  exitProcess: () async {},
  processStarter: (exe, args, {mode = ProcessStartMode.normal}) async {
    onProcessStarted?.call();
    final scriptPath = args[args.indexOf('-File') + 1];
    await File(p.join(p.dirname(scriptPath), 'started')).writeAsString('');
    return _FakeProcess();
  },
  httpClientFactory: () => _FakeHttpClient(handler),
);

void main() {
  test('valid signature over SHA256SUMS passes', () async {
    final keys = await _TestMinisignKeys.generate();
    final otherHash = await Blake2b(hashLengthInBytes: 64).hash(const <int>[]);
    final blakeHex = otherHash.bytes
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    expect(
      blakeHex,
      '786a02f742015903c6c6fd852552d272912f4740e15847618a86e217f71f5419'
      'd25e1031afee585313896444934eb04b903a685b1448b755d56f701afe9be2ce',
    );

    final payloadBytes = Uint8List.fromList(utf8.encode('MZ-installer-bytes'));
    final validSha = sha256Bytes(payloadBytes);
    final sumsBytes = Uint8List.fromList(
      utf8.encode('$validSha  Repultion-windows-x64-setup.exe\r\n'),
    );

    final pubTwoLine = keys.twoLinePublicKey();
    final pubTwoLineCrlf = keys.twoLinePublicKey(lineEnding: '\r\n');
    final pubSingleLine = keys.singleLinePublicKey();

    final sigEd = await keys.sign(sumsBytes, prehashed: false);
    final sigED = await keys.sign(sumsBytes, prehashed: true);
    final sigEDCrlf = await keys.sign(
      sumsBytes,
      prehashed: true,
      lineEnding: '\r\n',
    );
    final sigNoTrailingNl = await keys.sign(
      sumsBytes,
      prehashed: false,
      trailingNewline: false,
    );

    expect(await verifyMinisign(sumsBytes, sigEd, pubTwoLine), isTrue);
    expect(await verifyMinisign(sumsBytes, sigEd, pubSingleLine), isTrue);
    expect(await verifyMinisign(sumsBytes, sigED, pubTwoLine), isTrue);
    expect(await verifyMinisign(sumsBytes, sigED, pubTwoLineCrlf), isTrue);
    expect(await verifyMinisign(sumsBytes, sigEDCrlf, pubSingleLine), isTrue);
    expect(
      await verifyMinisign(sumsBytes, sigNoTrailingNl, pubTwoLine),
      isTrue,
    );

    // Order-independent release asset parsing for both SHA256SUMS and SHA256SUMS.txt.
    final parsedReordered = parseGitHubReleases([
      _releaseJson(
        tag: 'v0.2.10',
        assets: _standardAssets('v0.2.10', sigBeforeSums: true),
      ),
      _releaseJson(
        tag: 'v0.2.11',
        assets: _standardAssets(
          'v0.2.11',
          sumsName: 'SHA256SUMS.txt',
          sigName: 'SHA256SUMS.txt.minisig',
          sigBeforeSums: true,
        ),
      ),
    ]);
    expect(parsedReordered.first.sumsAsset?.name, 'SHA256SUMS.txt');
    expect(
      parsedReordered.first.sumsSignatureAsset?.name,
      'SHA256SUMS.txt.minisig',
    );
    expect(parsedReordered.last.sumsAsset?.name, 'SHA256SUMS');
    expect(parsedReordered.last.sumsSignatureAsset?.name, 'SHA256SUMS.minisig');

    // Full controller end-to-end verification for both "ED" and "Ed" signatures.
    for (final entry in [('ED', sigEDCrlf, pubTwoLine), ('Ed', sigEd, pubSingleLine)]) {
      final tmp = await Directory.systemTemp.createTemp('repultion_sig_ok_');
      addTearDown(() => tmp.delete(recursive: true));
      var started = false;
      final sigBytes = Uint8List.fromList(utf8.encode(entry.$2));

      final ctrl = await _makeController(
        tmp: tmp,
        currentVersion: '0.2.9',
        updatePublicKey: entry.$3,
        onProcessStarted: () => started = true,
        handler: (uri, headers) async {
          if (uri.host == 'api.github.com') {
            final body = utf8.encode(
              jsonEncode([
                _releaseJson(
                  tag: 'v0.2.10',
                  assets: _standardAssets('v0.2.10', sigBeforeSums: true),
                ),
              ]),
            );
            return _FakeResponse(
              statusCode: 200,
              contentLength: body.length,
              stream: Stream.value(body),
            );
          }
          if (uri.path.endsWith('SHA256SUMS.minisig')) {
            return _FakeResponse(
              statusCode: 200,
              contentLength: sigBytes.length,
              stream: Stream.value(sigBytes),
            );
          }
          if (uri.path.endsWith('SHA256SUMS')) {
            return _FakeResponse(
              statusCode: 200,
              contentLength: sumsBytes.length,
              stream: Stream.value(sumsBytes),
            );
          }
          return _FakeResponse(
            statusCode: 200,
            contentLength: payloadBytes.length,
            stream: Stream.value(payloadBytes),
          );
        },
      );
      addTearDown(ctrl.dispose);

      await ctrl.checkForUpdates(force: true);
      expect(await ctrl.downloadAndInstall(), isTrue, reason: entry.$1);
      expect(started, isTrue, reason: entry.$1);
    }
  });

  test('tampered SHA256SUMS fails', () async {
    final keys = await _TestMinisignKeys.generate();
    final pub = keys.twoLinePublicKey();
    final payloadBytes = Uint8List.fromList(utf8.encode('MZ-installer-bytes'));
    final validSha = sha256Bytes(payloadBytes);
    final sumsBytes = Uint8List.fromList(
      utf8.encode('$validSha  Repultion-windows-x64-setup.exe\n'),
    );

    final validEd = await keys.sign(sumsBytes, prehashed: false);
    final validED = await keys.sign(sumsBytes, prehashed: true);

    // 1-byte tamper in SHA256SUMS for both "Ed" and "ED".
    final tamperedSums = Uint8List.fromList(sumsBytes);
    tamperedSums[0] ^= 0x01;
    expect(await verifyMinisign(tamperedSums, validEd, pub), isFalse);
    expect(await verifyMinisign(tamperedSums, validED, pub), isFalse);

    // Tampered trusted comment.
    final lines = validED.trimRight().split('\n');
    final tamperedTrusted = [
      lines[0],
      lines[1],
      '${lines[2]}x',
      lines[3],
    ].join('\n');
    expect(await verifyMinisign(sumsBytes, tamperedTrusted, pub), isFalse);

    // Tampered global signature.
    final globalBytes = Uint8List.fromList(base64.decode(lines[3]));
    globalBytes[0] ^= 0x80;
    final tamperedGlobal = [
      lines[0],
      lines[1],
      lines[2],
      base64.encode(globalBytes),
    ].join('\n');
    expect(await verifyMinisign(sumsBytes, tamperedGlobal, pub), isFalse);

    // Mismatched key ID (even with the same underlying Ed25519 key).
    final wrongKeyIdSig = await keys.sign(
      sumsBytes,
      prehashed: true,
      keyIdOverride: const [0x99, 0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22],
    );
    expect(await verifyMinisign(sumsBytes, wrongKeyIdSig, pub), isFalse);

    // Unknown signature algorithm and wrong public key algorithm.
    final unknownAlgSig = await keys.sign(
      sumsBytes,
      prehashed: false,
      sigAlgOverride: const [0x58, 0x65],
    );
    expect(await verifyMinisign(sumsBytes, unknownAlgSig, pub), isFalse);
    expect(
      await verifyMinisign(
        sumsBytes,
        validED,
        keys.singleLinePublicKey(alg: const [0x45, 0x44]),
      ),
      isFalse,
    );

    // Extra line, trailing blank line, short signature, bare CR, bad prefixes.
    expect(await verifyMinisign(sumsBytes, '$validED\n', pub), isFalse);
    expect(await verifyMinisign(sumsBytes, '${validED}extra\n', pub), isFalse);
    expect(
      await verifyMinisign(sumsBytes, lines.take(3).join('\n'), pub),
      isFalse,
    );
    expect(
      await verifyMinisign(
        sumsBytes,
        [lines[0], lines[1], 'trusted comment: foo\rbar', lines[3]].join('\n'),
        pub,
      ),
      isFalse,
    );
    expect(
      await verifyMinisign(
        sumsBytes,
        ['comment: wrong', lines[1], lines[2], lines[3]].join('\n'),
        pub,
      ),
      isFalse,
    );
    expect(
      await verifyMinisign(
        sumsBytes,
        [lines[0], lines[1], 'trusted comment:no-space', lines[3]].join('\n'),
        pub,
      ),
      isFalse,
    );
    expect(
      await verifyMinisign(
        sumsBytes,
        ['untrusted comment:no-space', lines[1], lines[2], lines[3]].join('\n'),
        pub,
      ),
      isFalse,
    );
    expect(
      await verifyMinisign(
        sumsBytes,
        ['untrusted comment:', lines[1], lines[2], lines[3]].join('\n'),
        pub,
      ),
      isFalse,
    );
    expect(
      await verifyMinisign(
        sumsBytes,
        [lines[0], 'not-base64!!!', lines[2], lines[3]].join('\n'),
        pub,
      ),
      isFalse,
    );
    expect(
      await verifyMinisign(
        sumsBytes,
        [lines[0], base64.encode(Uint8List(73)), lines[2], lines[3]].join('\n'),
        pub,
      ),
      isFalse,
    );
    expect(
      await verifyMinisign(
        sumsBytes,
        [lines[0], lines[1], lines[2], base64.encode(Uint8List(63))].join('\n'),
        pub,
      ),
      isFalse,
    );
    // Non-canonical trailing padding bits in base64 (last char changed from '='-padded value).
    final nonCanonicalGlobal = Uint8List.fromList(base64.decode(lines[3]));
    expect(nonCanonicalGlobal.length, 64);
    final b64Global = base64.encode(nonCanonicalGlobal);
    // 64 bytes encode to 86 base64 chars + "==", leaving 4 unused padding bits.
    final badPadChar = b64Global[85] == 'A' ? 'B' : 'A';
    final nonCanonicalGlobalB64 = '${b64Global.substring(0, 85)}$badPadChar==';
    expect(
      await verifyMinisign(
        sumsBytes,
        [lines[0], lines[1], lines[2], nonCanonicalGlobalB64].join('\n'),
        pub,
      ),
      isFalse,
    );
    expect(
      await verifyMinisign(sumsBytes, validED, base64.encode(Uint8List(41))),
      isFalse,
    );

    // End-to-end: tampered SHA256SUMS on >= cutover AND forged signature on < cutover both fail closed.
    for (final caseData in [
      ('v0.2.10', '0.2.9', tamperedSums, validED, 'tampered sums'),
      ('v0.2.9', '0.2.8', sumsBytes, wrongKeyIdSig, 'forged pre-cutover sig'),
    ]) {
      final tmp = await Directory.systemTemp.createTemp('repultion_sig_bad_');
      addTearDown(() => tmp.delete(recursive: true));
      var started = false;
      final sigBytes = Uint8List.fromList(utf8.encode(caseData.$4));

      final ctrl = await _makeController(
        tmp: tmp,
        currentVersion: caseData.$2,
        updatePublicKey: pub,
        onProcessStarted: () => started = true,
        handler: (uri, headers) async {
          if (uri.host == 'api.github.com') {
            final body = utf8.encode(
              jsonEncode([
                _releaseJson(
                  tag: caseData.$1,
                  assets: _standardAssets(caseData.$1),
                ),
              ]),
            );
            return _FakeResponse(
              statusCode: 200,
              contentLength: body.length,
              stream: Stream.value(body),
            );
          }
          if (uri.path.endsWith('SHA256SUMS.minisig')) {
            return _FakeResponse(
              statusCode: 200,
              contentLength: sigBytes.length,
              stream: Stream.value(sigBytes),
            );
          }
          if (uri.path.endsWith('SHA256SUMS')) {
            return _FakeResponse(
              statusCode: 200,
              contentLength: caseData.$3.length,
              stream: Stream.value(caseData.$3),
            );
          }
          return _FakeResponse(
            statusCode: 200,
            contentLength: payloadBytes.length,
            stream: Stream.value(payloadBytes),
          );
        },
      );
      addTearDown(ctrl.dispose);

      await ctrl.checkForUpdates(force: true);
      expect(await ctrl.downloadAndInstall(), isFalse, reason: caseData.$5);
      expect(started, isFalse, reason: caseData.$5);
      expect(ctrl.state.phase, AppUpdatePhase.error, reason: caseData.$5);
      expect(
        ctrl.state.errorMessage,
        contains('SHA256SUMS.minisig'),
        reason: caseData.$5,
      );
      final leftovers = tmp
          .listSync()
          .where((e) => p.basename(e.path).startsWith(kRepultionOtaTempPrefix))
          .toList();
      expect(leftovers, isEmpty, reason: caseData.$5);
    }

    // End-to-end: HTTP error fetching SHA256SUMS.minisig fails closed and cleans up.
    final tmpHttp = await Directory.systemTemp.createTemp('repultion_sig_404_');
    addTearDown(() => tmpHttp.delete(recursive: true));
    var started404 = false;
    final ctrl404 = await _makeController(
      tmp: tmpHttp,
      currentVersion: '0.2.9',
      updatePublicKey: pub,
      onProcessStarted: () => started404 = true,
      handler: (uri, headers) async {
        if (uri.host == 'api.github.com') {
          final body = utf8.encode(
            jsonEncode([
              _releaseJson(tag: 'v0.2.10', assets: _standardAssets('v0.2.10')),
            ]),
          );
          return _FakeResponse(
            statusCode: 200,
            contentLength: body.length,
            stream: Stream.value(body),
          );
        }
        if (uri.path.endsWith('SHA256SUMS.minisig')) {
          return _FakeResponse(
            statusCode: 404,
            contentLength: 0,
            stream: const Stream<List<int>>.empty(),
          );
        }
        if (uri.path.endsWith('SHA256SUMS')) {
          return _FakeResponse(
            statusCode: 200,
            contentLength: sumsBytes.length,
            stream: Stream.value(sumsBytes),
          );
        }
        return _FakeResponse(
          statusCode: 200,
          contentLength: payloadBytes.length,
          stream: Stream.value(payloadBytes),
        );
      },
    );
    addTearDown(ctrl404.dispose);
    await ctrl404.checkForUpdates(force: true);
    expect(await ctrl404.downloadAndInstall(), isFalse);
    expect(started404, isFalse);
    expect(ctrl404.state.phase, AppUpdatePhase.error);
    expect(ctrl404.state.errorMessage, contains('SHA256SUMS.minisig'));
    expect(
      tmpHttp
          .listSync()
          .where((e) => p.basename(e.path).startsWith(kRepultionOtaTempPrefix))
          .toList(),
      isEmpty,
    );
  });

  test(
    'missing signature blocks install for releases after the cutover version',
    () async {
      final keys = await _TestMinisignKeys.generate();
      final pub = keys.twoLinePublicKey();
      final payloadBytes = Uint8List.fromList(
        utf8.encode('MZ-installer-bytes'),
      );
      final validSha = sha256Bytes(payloadBytes);
      final sumsBytes = Uint8List.fromList(
        utf8.encode('$validSha  Repultion-windows-x64-setup.exe\n'),
      );

      final recorded = <(String, String, String)>[];
      void sink(String level, String tag, String msg) {
        recorded.add((level, tag, msg));
      }

      registerDiagLogSink(sink);
      addTearDown(() => unregisterDiagLogSink(sink));

      // Release == cutover (0.2.10) and > cutover (0.2.11) block BEFORE asset download.
      for (final tag in ['v0.2.10', 'v0.2.11']) {
        final tmp = await Directory.systemTemp.createTemp('repultion_nosig_');
        addTearDown(() => tmp.delete(recursive: true));
        var assetDownloaded = false;
        var started = false;
        final ctrl = await _makeController(
          tmp: tmp,
          currentVersion: '0.2.9',
          updatePublicKey: pub,
          onProcessStarted: () => started = true,
          handler: (uri, headers) async {
            if (uri.host == 'api.github.com') {
              final body = utf8.encode(
                jsonEncode([
                  _releaseJson(
                    tag: tag,
                    assets: _standardAssets(tag, sigName: null),
                  ),
                ]),
              );
              return _FakeResponse(
                statusCode: 200,
                contentLength: body.length,
                stream: Stream.value(body),
              );
            }
            if (uri.path.endsWith('.exe')) assetDownloaded = true;
            return _FakeResponse(
              statusCode: 200,
              contentLength: sumsBytes.length,
              stream: Stream.value(sumsBytes),
            );
          },
        );
        addTearDown(ctrl.dispose);

        await ctrl.checkForUpdates(force: true);
        expect(await ctrl.downloadAndInstall(), isFalse, reason: tag);
        expect(assetDownloaded, isFalse, reason: tag);
        expect(started, isFalse, reason: tag);
        expect(ctrl.state.phase, AppUpdatePhase.error, reason: tag);
        expect(
          ctrl.state.errorMessage,
          contains('SHA256SUMS.minisig'),
          reason: tag,
        );
      }

      // Insecure http:// signature URL blocks BEFORE asset download.
      final tmpHttp = await Directory.systemTemp.createTemp(
        'repultion_http_sig_',
      );
      addTearDown(() => tmpHttp.delete(recursive: true));
      var httpAssetDownloaded = false;
      final ctrlHttp = await _makeController(
        tmp: tmpHttp,
        currentVersion: '0.2.9',
        updatePublicKey: pub,
        handler: (uri, headers) async {
          if (uri.host == 'api.github.com') {
            final body = utf8.encode(
              jsonEncode([
                _releaseJson(
                  tag: 'v0.2.10',
                  assets: _standardAssets(
                    'v0.2.10',
                    sigUrl:
                        'http://github.com/$kRepultionReleasesRepo/releases/download/v0.2.10/SHA256SUMS.minisig',
                  ),
                ),
              ]),
            );
            return _FakeResponse(
              statusCode: 200,
              contentLength: body.length,
              stream: Stream.value(body),
            );
          }
          if (uri.path.endsWith('.exe')) httpAssetDownloaded = true;
          return _FakeResponse(
            statusCode: 200,
            contentLength: sumsBytes.length,
            stream: Stream.value(sumsBytes),
          );
        },
      );
      addTearDown(ctrlHttp.dispose);
      await ctrlHttp.checkForUpdates(force: true);
      expect(await ctrlHttp.downloadAndInstall(), isFalse);
      expect(httpAssetDownloaded, isFalse);
      expect(ctrlHttp.state.phase, AppUpdatePhase.error);
      expect(ctrlHttp.state.errorMessage, contains('SHA256SUMS.minisig'));

      // Release < cutover (0.2.9) without signature logs WARN and installs via SHA-256.
      final tmpPre = await Directory.systemTemp.createTemp('repultion_pre_');
      addTearDown(() => tmpPre.delete(recursive: true));
      var preStarted = false;
      final ctrlPre = await _makeController(
        tmp: tmpPre,
        currentVersion: '0.2.8',
        updatePublicKey: pub,
        onProcessStarted: () => preStarted = true,
        handler: (uri, headers) async {
          if (uri.host == 'api.github.com') {
            final body = utf8.encode(
              jsonEncode([
                _releaseJson(
                  tag: 'v0.2.9',
                  assets: _standardAssets('v0.2.9', sigName: null),
                ),
              ]),
            );
            return _FakeResponse(
              statusCode: 200,
              contentLength: body.length,
              stream: Stream.value(body),
            );
          }
          if (uri.path.endsWith('SHA256SUMS')) {
            return _FakeResponse(
              statusCode: 200,
              contentLength: sumsBytes.length,
              stream: Stream.value(sumsBytes),
            );
          }
          return _FakeResponse(
            statusCode: 200,
            contentLength: payloadBytes.length,
            stream: Stream.value(payloadBytes),
          );
        },
      );
      addTearDown(ctrlPre.dispose);
      await ctrlPre.checkForUpdates(force: true);
      expect(await ctrlPre.downloadAndInstall(), isTrue);
      expect(preStarted, isTrue);
      expect(
        recorded.any(
          (e) => e.$1 == 'WARN' && e.$2 == 'APP_UPDATER_SIGNATURE_MISSING',
        ),
        isTrue,
      );

      // Empty updatePublicKey logs WARN and installs via SHA-256 even >= cutover.
      final tmpNoKey = await Directory.systemTemp.createTemp('repultion_nokey_');
      addTearDown(() => tmpNoKey.delete(recursive: true));
      var noKeyStarted = false;
      final ctrlNoKey = await _makeController(
        tmp: tmpNoKey,
        currentVersion: '0.2.9',
        updatePublicKey: '',
        onProcessStarted: () => noKeyStarted = true,
        handler: (uri, headers) async {
          if (uri.host == 'api.github.com') {
            final body = utf8.encode(
              jsonEncode([
                _releaseJson(
                  tag: 'v0.2.12',
                  assets: _standardAssets('v0.2.12', sigName: null),
                ),
              ]),
            );
            return _FakeResponse(
              statusCode: 200,
              contentLength: body.length,
              stream: Stream.value(body),
            );
          }
          if (uri.path.endsWith('SHA256SUMS')) {
            return _FakeResponse(
              statusCode: 200,
              contentLength: sumsBytes.length,
              stream: Stream.value(sumsBytes),
            );
          }
          return _FakeResponse(
            statusCode: 200,
            contentLength: payloadBytes.length,
            stream: Stream.value(payloadBytes),
          );
        },
      );
      addTearDown(ctrlNoKey.dispose);
      await ctrlNoKey.checkForUpdates(force: true);
      expect(await ctrlNoKey.downloadAndInstall(), isTrue);
      expect(noKeyStarted, isTrue);
      expect(
        recorded.any(
          (e) => e.$1 == 'WARN' && e.$2 == 'APP_UPDATER_NO_PUBLIC_KEY',
        ),
        isTrue,
      );
    },
  );

  test('requiresUpdateSignature fails closed on empty or non-semver versions', () {
    expect(requiresUpdateSignature('', '0.2.10'), isTrue);
    expect(requiresUpdateSignature('   ', '0.2.10'), isTrue);
    expect(requiresUpdateSignature('not-a-version', '0.2.10'), isTrue);
    expect(requiresUpdateSignature('v', '0.2.10'), isTrue);
    expect(requiresUpdateSignature('0.2.9-beta.1', '0.2.10'), isTrue);
    expect(requiresUpdateSignature('0.2.9', '0.2.10'), isFalse);
    expect(requiresUpdateSignature('0.2.10', '0.2.10'), isTrue);
    expect(requiresUpdateSignature('0.2.11', '0.2.10'), isTrue);
  });
}
