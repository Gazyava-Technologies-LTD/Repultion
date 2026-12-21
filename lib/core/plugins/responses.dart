typedef ExtensionRpc = Future<Map<String, dynamic>?> Function(
  String method,
  Map<String, dynamic> body,
);

List<T> rpcItems<T>(Object? value, T Function(Map<String, dynamic>) fromJson) =>
    List.unmodifiable(
      (value is List ? value : const []).whereType<Map>().map(
        (item) => fromJson(item.cast<String, dynamic>()),
      ),
    );

Map<String, dynamic> pluginRpcResponse(Map<String, dynamic> response) =>
    response['response'] is Map
    ? (response['response'] as Map).cast<String, dynamic>()
    : response;

void checkExtensionResponse(
  Map<String, dynamic> response,
  String failureMessage,
) {
  if (response['success'] == false) {
    final message = response['message']?.toString() ?? '';
    throw StateError(message.isEmpty ? failureMessage : message);
  }
}
