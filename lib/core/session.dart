import 'agy_ffi.dart' show kLanguageServerService;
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
  draft,
}

bool jsonEquals(Object? a, Object? b) {
  if (identical(a, b)) return true;
  if (a == null || b == null) return false;
  if (a is List && b is List) {
    final len = a.length;
    if (len != b.length) return false;
    for (var i = 0; i < len; i++) {
      if (!jsonEquals(a[i], b[i])) return false;
    }
    return true;
  }
  if (a is Map && b is Map) {
    if (a.length != b.length) return false;
    for (final key in a.keys) {
      if (!b.containsKey(key) || !jsonEquals(a[key], b[key])) return false;
    }
    return true;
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

  String? activeRemoteId;

  RemoteHostDescriptor? activeRemoteDescriptor;

  String? lastError;

  static const Set<String> _localOnlyLanguageServerMethods = {
    'RetrieveUserQuotaSummary',
    'GetRemoteControlInfo',
    'MintRemoteControlPairingSecret',
    'SubscribeRemoteControlSessions',
    'UnpairRemoteControlDevice',
  };

  /// Routes LanguageServerService requests through `/remote/<remoteId>/...`
  /// when an SSH remote host is selected (including Auth, UserStatus, and model
  /// catalog RPCs so the remote `language_server` populates its own
  /// `modelcatalog.globalCatalog` and reports its real sign-in state), while
  /// keeping local quota cache, Remote Control, and `RemotingService` calls on
  /// the local language server.
  String resolveServiceForRpc(String service, String method) {
    final rid = activeRemoteId;
    if (rid == null || rid.isEmpty) return service;
    if (service != kLanguageServerService) return service;
    if (_localOnlyLanguageServerMethods.contains(method)) return service;
    return 'remote/${Uri.encodeComponent(rid)}/$service';
  }
}
