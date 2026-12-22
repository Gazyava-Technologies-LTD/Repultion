import 'models.dart';

typedef RpcCall = Future<Map<String, dynamic>> Function(
  String method, [
  Map<String, dynamic> body,
  String service,
  Duration timeout,
]);
typedef NotifyChanges = void Function(
  Set<ChangeSlice> slices, {
  bool shellVisible,
});
typedef ReportCaught = void Function(
  String tag,
  Object error, [
  StackTrace? stack,
  String level,
]);

enum ChangeSlice {
  server,
  settings,
  conversation,
  mainConversation,
  splitConversation,
  workspace,
  terminal,
  extensions,
  sidebar,
  voice,
}

bool jsonEquals(Object? a, Object? b) {
  if (identical(a, b)) return true;
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!jsonEquals(a[i], b[i])) return false;
    }
    return true;
  }
  if (a is Map && b is Map) {
    return a.length == b.length &&
        a.entries.every(
          (entry) =>
              b.containsKey(entry.key) && jsonEquals(entry.value, b[entry.key]),
        );
  }
  return a == b;
}

class ServerSession {
  bool receivedTerminalOutput = false;

  bool disposed = false;

  ServerStatus serverStatus = const ServerStatus();

  ClientSettings settings = const ClientSettings();

  int serverContext = 0;

  bool switchingProfile = false;

  String? startingProfileId;

  String? serverProfileId;

  String? discoveredBinaryPath;

  List<CloudEnvironmentInfo> cloudEnvironments = const [];

  String? lastError;
}
