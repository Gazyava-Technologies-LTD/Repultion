import 'dart:async';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../../l10n/strings.dart';
import '../../core/agy_controller.dart' show AgyController;
import '../../core/diag_reporter.dart';

/// Makes the preference available to Markdown in routes, dialogs, and previews.
class RemoteImageSettings extends StatelessWidget {
  const RemoteImageSettings({
    super.key,
    required this.controller,
    required this.child,
  });

  final AgyController controller;
  final Widget child;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller.settingsChanges,
    child: child,
    builder: (context, child) => _RemoteImagePreference(
      value: controller.settings.loadRemoteImages,
      child: child!,
    ),
  );
}

class _RemoteImagePreference extends InheritedWidget {
  const _RemoteImagePreference({required this.value, required super.child});

  final bool value;

  @override
  bool updateShouldNotify(_RemoteImagePreference oldWidget) =>
      value != oldWidget.value;
}

class RemoteImageGate extends StatefulWidget {
  const RemoteImageGate({super.key, required this.uri, required this.builder});

  final Uri uri;
  final Widget Function(BuildContext) builder;

  @override
  State<RemoteImageGate> createState() => _RemoteImageGateState();
}

class _RemoteImageGateState extends State<RemoteImageGate> {
  bool _allowed = false;

  @override
  void didUpdateWidget(RemoteImageGate oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.uri != oldWidget.uri) _allowed = false;
  }

  @override
  Widget build(BuildContext context) {
    final host = widget.uri.host;
    if (!isFetchableRemoteImageHost(widget.uri)) {
      return Padding(
        padding: EdgeInsets.all(14),
        child: Text(context.tr('Remote image address blocked')),
      );
    }
    final autoLoad =
        context
            .dependOnInheritedWidgetOfExactType<_RemoteImagePreference>()
            ?.value ??
        false;
    if (autoLoad || _allowed) return widget.builder(context);

    return Padding(
      padding: const EdgeInsets.all(10),
      child: Center(
        child: OutlinedButton(
          onPressed: () => setState(() => _allowed = true),
          child: Text(context.tr('Load image from {0}', [host])),
        ),
      ),
    );
  }
}

final _dnsLabel = RegExp(r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$');
final _numericLabel = RegExp(r'^(?:[0-9]+|0x[0-9a-f]+)$');

/// Performs checks that do not require DNS. DNS results are checked when the
/// client opens the connection.
bool isFetchableRemoteImageHost(Uri uri) {
  if ((!uri.isScheme('http') && !uri.isScheme('https')) ||
      uri.userInfo.isNotEmpty ||
      uri.port <= 0 ||
      uri.port > 65535) {
    return false;
  }
  final literal = InternetAddress.tryParse(uri.host);
  if (literal != null) return _isPublicAddress(literal);

  final host = uri.host.endsWith('.')
      ? uri.host.substring(0, uri.host.length - 1)
      : uri.host;
  final labels = host.split('.');
  return host.length <= 253 &&
      labels.length > 1 &&
      labels.every(_dnsLabel.hasMatch) &&
      !labels.every(_numericLabel.hasMatch) &&
      !const {'localhost', 'local', 'internal'}.contains(labels.last) &&
      host != 'home.arpa' &&
      !host.endsWith('.home.arpa');
}

bool _isPublicAddress(InternetAddress address) {
  final bytes = address.rawAddress;
  if (address.type == InternetAddressType.IPv4) {
    // IANA special-purpose, private, multicast, and reserved ranges.
    return switch ((bytes[0], bytes[1], bytes[2])) {
      (0 || 10 || 127 || >= 224, _, _) ||
      (100, >= 64 && <= 127, _) ||
      (169, 254, _) ||
      (172, >= 16 && <= 31, _) ||
      (192, 0, 0 || 2) ||
      (192, 88, 99) ||
      (192, 168, _) ||
      (198, 18 || 19, _) ||
      (198, 51, 100) ||
      (203, 0, 113) => false,
      _ => true,
    };
  }
  if (address.type != InternetAddressType.IPv6) return false;

  // Require global unicast and exclude special-purpose, transition, and
  // documentation prefixes within it. Mapped IPv4 and local IPv6 are outside it.
  return switch ((bytes[0], bytes[1], bytes[2], bytes[3])) {
    (0x20, 0x01, <= 0x01, _) ||
    (0x20, 0x01, 0x0d, 0xb8) ||
    (0x20, 0x02, _, _) ||
    (0x3f, 0xff, <= 0x0f, _) => false,
    (>= 0x20 && <= 0x3f, _, _, _) => true,
    _ => false,
  };
}

Future<ConnectionTask<Socket>> _connect(Uri uri, InternetAddress address) =>
    uri.isScheme('https')
    // A DNS result keeps the original host for certificate verification
    // while the socket connects to the already checked numeric address.
    ? SecureSocket.startConnect(address, uri.port)
    : Socket.startConnect(address, uri.port);

const _redirectStatuses = {
  HttpStatus.movedPermanently,
  HttpStatus.found,
  HttpStatus.seeOther,
  HttpStatus.temporaryRedirect,
  HttpStatus.permanentRedirect,
};
const _maxRedirects = 5;

class CappedNetworkImage extends ImageProvider<CappedNetworkImage> {
  const CappedNetworkImage(
    this.uri, {
    this.maxBytes = 15 << 20,
    this.timeout = const Duration(seconds: 20),
  });

  final Uri uri;
  final int maxBytes;
  final Duration timeout;

  @override
  Future<CappedNetworkImage> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(
    CappedNetworkImage key,
    ImageDecoderCallback decode,
  ) => MultiFrameImageStreamCompleter(
    codec: key._load(decode),
    scale: 1,
    debugLabel: key.uri.host,
  );

  Future<ui.Codec> _load(ImageDecoderCallback decode) async {
    try {
      final bytes = await fetchBytes();
      return await decode(await ui.ImmutableBuffer.fromUint8List(bytes));
    } catch (error, stack) {
      // A failure can precede insertion into the image cache.
      scheduleMicrotask(() => PaintingBinding.instance.imageCache.evict(this));
      Error.throwWithStackTrace(error, stack);
    }
  }

  @visibleForTesting
  Future<Uint8List> fetchBytes({
    Future<List<InternetAddress>> Function(String host) lookup =
        InternetAddress.lookup,
    Future<ConnectionTask<Socket>> Function(Uri uri, InternetAddress address)
        connect =
        _connect,
  }) async {
    if (!isFetchableRemoteImageHost(uri)) {
      throw const HttpException('Remote image address blocked');
    }
    if (maxBytes <= 0 || timeout <= Duration.zero) {
      throw ArgumentError('Remote image limits must be positive');
    }

    var stopped = false;
    StreamIterator<List<int>>? body;
    final client = HttpClient()
      ..autoUncompress = false
      ..findProxy = (_) => 'DIRECT';
    client.connectionFactory = (target, _, _) async {
      final literal = InternetAddress.tryParse(target.host);
      final addresses = literal == null ? await lookup(target.host) : [literal];
      if (stopped) throw const HttpException('Remote image download stopped');
      if (addresses.isEmpty || !addresses.every(_isPublicAddress)) {
        throw const HttpException('Remote image address blocked');
      }

      final task = await connect(target, addresses.first);
      if (stopped) {
        unawaited(
          task.socket.then<void>(
            (socket) => socket.destroy(),
            onError: (Object error, StackTrace stack) => reportCaughtError(
              'REMOTE_IMAGE_CONNECT',
              error,
              stack,
              'DEBUG',
            ),
          ),
        );
        task.cancel();
        throw const HttpException('Remote image download stopped');
      }
      return task;
    };

    Future<Uint8List> download() async {
      var target = uri.removeFragment();
      for (var redirects = 0; ; redirects++) {
        final request = await client.getUrl(target);
        if (stopped) throw const HttpException('Remote image download stopped');
        request
          ..followRedirects = false
          ..persistentConnection = false;
        request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
        final response = await request.close();
        if (stopped) throw const HttpException('Remote image download stopped');

        if (_redirectStatuses.contains(response.statusCode)) {
          final location = response.headers.value(HttpHeaders.locationHeader);
          final redirect = location == null ? null : Uri.tryParse(location);
          final next = redirect == null
              ? null
              : target.resolveUri(redirect).removeFragment();
          // Consent applies to the origin shown on the image button.
          if (redirects == _maxRedirects ||
              next == null ||
              !isFetchableRemoteImageHost(next) ||
              next.origin != uri.origin ||
              next == target) {
            throw const HttpException('Remote image redirect blocked');
          }
          // With persistence disabled, cancelling discards this response
          // without waiting for its body to arrive.
          final redirectBody = response.listen(null);
          await redirectBody.cancel();
          if (stopped) {
            throw const HttpException('Remote image download stopped');
          }
          target = next;
          continue;
        }
        if (response.statusCode != HttpStatus.ok) {
          throw HttpException(
            'Remote image HTTP status ${response.statusCode}',
          );
        }
        final encoding = response.headers.value(
          HttpHeaders.contentEncodingHeader,
        );
        if (encoding != null && encoding.trim().toLowerCase() != 'identity') {
          throw const HttpException('Remote image content encoding blocked');
        }
        if (response.contentLength > maxBytes) {
          throw const HttpException('Remote image exceeds size limit');
        }

        final bytes = BytesBuilder(copy: false);
        final iterator = body = StreamIterator(response);
        while (await iterator.moveNext()) {
          final chunk = iterator.current;
          if (chunk.length > maxBytes - bytes.length) {
            throw const HttpException('Remote image exceeds size limit');
          }
          bytes.add(chunk);
        }
        if (bytes.isEmpty) throw const HttpException('Remote image is empty');
        return bytes.takeBytes();
      }
    }

    try {
      return await download().timeout(timeout);
    } finally {
      stopped = true;
      client.close(force: true);
      final iterator = body;
      if (iterator != null) {
        unawaited(
          iterator.cancel().catchError((Object error, StackTrace stack) {
            reportCaughtError('REMOTE_IMAGE_BODY', error, stack, 'DEBUG');
          }),
        );
      }
    }
  }

  @override
  bool operator ==(Object other) =>
      other is CappedNetworkImage &&
      other.uri == uri &&
      other.maxBytes == maxBytes &&
      other.timeout == timeout;

  @override
  int get hashCode => Object.hash(uri, maxBytes, timeout);
}
