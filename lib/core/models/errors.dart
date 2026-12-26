import 'dart:async';

/// Error returned by an RPC call, carrying an optional backend/protocol code.
class RpcError implements Exception {
  const RpcError(this.message, {this.code});

  final String message;
  final String? code;

  /// True when the RPC failed with a cancellation code (`canceled`/`cancelled`).
  bool get isCancelled {
    final normalized = code?.trim().toLowerCase();
    return normalized == 'canceled' || normalized == 'cancelled';
  }

  @override
  String toString() => message;
}

/// Sentinel error for a cancelled RPC operation.
class RpcCancelledException extends RpcError {
  const RpcCancelledException([
    super.message = 'Request cancelled',
    String? code,
  ]) : super(code: code ?? 'canceled');
}

final RegExp _kRpcErrorCodePattern = RegExp(
  r'^rpc error \(([^)]+)\):',
  caseSensitive: false,
);

/// Extracts the protocol error code from `rpc error (<code>): <message>`.
String? parseRpcErrorCode(String rawMessage) =>
    _kRpcErrorCodePattern.firstMatch(rawMessage)?.group(1)?.trim();

/// Returns true when [error] represents cancellation by type or RPC code.
bool isCancelledError(Object error) =>
    error is RpcCancelledException || (error is RpcError && error.isCancelled);

/// Formats [error] for user-facing messages without Dart's `Bad state:` prefix
/// or raw `TimeoutException after 0:10:00.000000:` formatting.
String userMessage(Object error) {
  if (error is RpcError) {
    if (error.message.trim().isNotEmpty) return error.message;
    final code = error.code?.trim() ?? '';
    return code.isNotEmpty ? 'RPC error ($code)' : 'Request failed';
  }
  if (error is StateError) {
    return error.message.trim().isNotEmpty ? error.message : 'Unexpected error';
  }
  if (error is TimeoutException) {
    final msg = error.message?.trim();
    final duration = error.duration;
    final suffix = duration == null ? '' : ' (${_formatTimeout(duration)})';
    if (msg != null && msg.isNotEmpty) return '$msg$suffix';
    return 'Timed out$suffix';
  }
  return error.toString();
}

String _formatTimeout(Duration d) {
  if (d <= Duration.zero || d.inMicroseconds % 1000 != 0) {
    return d.toString();
  }
  final totalMs = d.inMilliseconds;
  final ms = totalMs % 1000;
  final totalSeconds = totalMs ~/ 1000;
  final seconds = totalSeconds % 60;
  final totalMinutes = totalSeconds ~/ 60;
  final minutes = totalMinutes % 60;
  final hours = totalMinutes ~/ 60;
  final parts = <String>[
    if (hours > 0) '${hours}h',
    if (minutes > 0) '${minutes}m',
    if (seconds > 0) '${seconds}s',
    if (ms > 0) '${ms}ms',
  ];
  return parts.join(' ');
}
